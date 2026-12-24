// Package gateway implements the VPN gateway (server-side).
//
// Architecture:
//   Client (Keenetic TUN) ←──TCP──→ Gateway ←──TUN/NAT──→ Internet
//
// Protocol "raw" (mode=raw):
//   Each connection carries framed IP packets.
//   Frame format:  [ 4 bytes big-endian length ][ <length> bytes IP packet ]
//
// Authentication:
//   On connect the client sends a JSON handshake:
//     {"version":1,"device_id":"<32hex>","token":"<session token>"}
//   Gateway validates token against the API server (or local cache),
//   then enters packet forwarding mode.
package gateway

import (
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/exec"
	"sync"
	"sync/atomic"
	"time"

	"vpn-server/internal/tunnel"
)

const (
	maxPacketSize  = 65535
	handshakeTimeout = 10 * time.Second
	frameHeaderSize  = 4

	// errorBackoff — пауза после ошибки в бесконечном цикле, чтобы устойчивая
	// ошибка (сломанный TUN, нехватка дескрипторов) не превращалась в
	// горячий цикл, пишущий в лог миллионы строк в секунду.
	errorBackoff = time.Second

	// logInterval — не чаще одной строки лога на ключ за этот интервал.
	logInterval = 10 * time.Second
)

var (
	logMu   sync.Mutex
	logLast = map[string]time.Time{}
	logSupp = map[string]int{}
)

// logLimited пишет в лог не чаще одного раза за logInterval на key; число
// пропущенных за это время сообщений добавляется к следующей записи.
// Нужна для сообщений, частоту которых определяет не мы: ошибки на каждый
// пакет и подключения посторонних сканеров на открытом порту.
func logLimited(key, format string, args ...any) {
	logMu.Lock()
	now := time.Now()
	if last, ok := logLast[key]; ok && now.Sub(last) < logInterval {
		logSupp[key]++
		logMu.Unlock()
		return
	}
	logLast[key] = now
	skipped := logSupp[key]
	logSupp[key] = 0
	logMu.Unlock()

	msg := fmt.Sprintf(format, args...)
	if skipped > 0 {
		msg += fmt.Sprintf(" (+%d similar suppressed)", skipped)
	}
	log.Print(msg)
}

// Gateway is the server-side VPN endpoint.
type Gateway struct {
	cfg    Config
	tun    *tunnel.TUN
	mu     sync.Mutex
	peers  map[string]*peer // device_id → peer
	closed atomic.Bool
}

// Config holds gateway configuration.
type Config struct {
	// ListenAddr is the TCP address to accept client connections on (e.g. ":56000").
	ListenAddr string

	// TUNName is the kernel TUN interface name (e.g. "wdttraw0").
	TUNName string

	// TUNAddr is the server-side TUN address in CIDR notation (e.g. "10.100.0.1/16").
	TUNAddr string

	// TUNMTU is the MTU of the TUN interface (default 1420).
	TUNMTU int

	// ClientPool is the pool of client addresses (e.g. "10.100.1.0/24").
	// Each connecting device gets an address from this pool.
	ClientPool string

	// ValidateToken is called to check if a device token is valid.
	// If nil, all tokens are accepted (insecure — use only for testing).
	ValidateToken func(deviceID, token string) bool

	// NATInterface is the outbound interface for NAT (e.g. "eth0").
	NATInterface string
}

type peer struct {
	deviceID  string
	assignedIP net.IP
	conn      net.Conn
	lastSeen  time.Time
}

// New creates a Gateway. Call Run to start accepting connections.
func New(cfg Config) (*Gateway, error) {
	if cfg.TUNMTU == 0 {
		cfg.TUNMTU = 1420
	}
	if cfg.TUNAddr == "" {
		cfg.TUNAddr = "10.100.0.1/16"
	}
	if cfg.ClientPool == "" {
		cfg.ClientPool = "10.100.1.0/24"
	}

	tun, err := tunnel.Open(cfg.TUNName, cfg.TUNMTU)
	if err != nil {
		return nil, fmt.Errorf("open tun: %w", err)
	}
	if err := tun.SetupAddr(cfg.TUNAddr); err != nil {
		tun.Close()
		return nil, fmt.Errorf("tun addr: %w", err)
	}
	log.Printf("gateway: TUN %s up, addr=%s mtu=%d", tun.Name(), cfg.TUNAddr, cfg.TUNMTU)

	gw := &Gateway{
		cfg:   cfg,
		tun:   tun,
		peers: make(map[string]*peer),
	}

	if err := gw.setupNAT(); err != nil {
		tun.Close()
		return nil, fmt.Errorf("nat setup: %w", err)
	}

	return gw, nil
}

// Run starts the gateway — listens for connections and forwards packets.
// Blocking; returns when ctx is cancelled or an error occurs.
func (g *Gateway) Run() error {
	ln, err := net.Listen("tcp", g.cfg.ListenAddr)
	if err != nil {
		return fmt.Errorf("listen %s: %w", g.cfg.ListenAddr, err)
	}
	defer ln.Close()
	log.Printf("gateway: listening on %s", g.cfg.ListenAddr)

	// Start TUN → peers forwarder in background
	go g.tunReader()

	for {
		conn, err := ln.Accept()
		if err != nil {
			if g.closed.Load() {
				return nil
			}
			logLimited("accept", "gateway: accept error: %v", err)
			time.Sleep(errorBackoff)
			continue
		}
		go g.handleConn(conn)
	}
}

// Close shuts down the gateway.
func (g *Gateway) Close() error {
	g.closed.Store(true)
	return g.tun.Close()
}

// ---------------------------------------------------------------------------
// Connection handler
// ---------------------------------------------------------------------------

func (g *Gateway) handleConn(conn net.Conn) {
	defer conn.Close()
	remote := conn.RemoteAddr().String()
	conn.SetDeadline(time.Now().Add(handshakeTimeout))

	// Read handshake
	var hs struct {
		Version  int    `json:"version"`
		DeviceID string `json:"device_id"`
		Token    string `json:"token"`
	}
	dec := json.NewDecoder(io.LimitReader(conn, 4096))
	if err := dec.Decode(&hs); err != nil {
		logLimited("handshake", "gateway: %s handshake error: %v", remote, err)
		conn.Write([]byte(`{"error":"bad handshake"}` + "\n"))
		return
	}
	if hs.Version != 1 {
		conn.Write([]byte(`{"error":"unsupported version"}` + "\n"))
		return
	}
	if !isHex32(hs.DeviceID) {
		conn.Write([]byte(`{"error":"invalid device_id"}` + "\n"))
		return
	}

	// Validate token
	if g.cfg.ValidateToken != nil && !g.cfg.ValidateToken(hs.DeviceID, hs.Token) {
		logLimited("auth", "gateway: %s auth rejected device=%s", remote, hs.DeviceID)
		conn.Write([]byte(`{"error":"unauthorized"}` + "\n"))
		return
	}

	// Assign IP
	assignedIP := g.assignIP(hs.DeviceID)
	if assignedIP == nil {
		conn.Write([]byte(`{"error":"no addresses available"}` + "\n"))
		return
	}

	// Send OK + assigned IP
	resp, _ := json.Marshal(map[string]string{
		"status":      "ok",
		"assigned_ip": assignedIP.String(),
		"server_ip":   serverIP(g.cfg.TUNAddr),
		"mtu":         fmt.Sprint(g.cfg.TUNMTU),
	})
	resp = append(resp, '\n')
	conn.Write(resp)

	conn.SetDeadline(time.Time{}) // clear deadline

	log.Printf("gateway: device=%s ip=%s remote=%s — forwarding", hs.DeviceID, assignedIP, remote)

	// Register peer
	p := &peer{
		deviceID:   hs.DeviceID,
		assignedIP: assignedIP,
		conn:       conn,
		lastSeen:   time.Now(),
	}
	g.mu.Lock()
	g.peers[hs.DeviceID] = p
	g.mu.Unlock()
	defer func() {
		g.mu.Lock()
		delete(g.peers, hs.DeviceID)
		g.mu.Unlock()
		log.Printf("gateway: device=%s disconnected", hs.DeviceID)
	}()

	// client → TUN
	g.peerReader(p)
}

// peerReader reads framed packets from one client connection and writes to TUN.
func (g *Gateway) peerReader(p *peer) {
	buf := make([]byte, maxPacketSize+frameHeaderSize)
	for {
		// Read 4-byte length header
		if _, err := io.ReadFull(p.conn, buf[:frameHeaderSize]); err != nil {
			return
		}
		length := binary.BigEndian.Uint32(buf[:frameHeaderSize])
		if length == 0 || length > maxPacketSize {
			logLimited("badlen", "gateway: device=%s invalid packet length %d", p.deviceID, length)
			return
		}
		// Read packet
		pkt := buf[frameHeaderSize : frameHeaderSize+length]
		if _, err := io.ReadFull(p.conn, pkt); err != nil {
			return
		}
		p.lastSeen = time.Now()

		// Write to TUN (kernel routes it to internet via NAT)
		if _, err := g.tun.Write(pkt[:length]); err != nil {
			logLimited("tunwrite", "gateway: tun write error: %v", err)
		}
	}
}

// tunReader reads packets from TUN and dispatches to the correct peer.
func (g *Gateway) tunReader() {
	buf := make([]byte, maxPacketSize+frameHeaderSize)
	hdr := buf[:frameHeaderSize]
	pkt := buf[frameHeaderSize:]

	for {
		n, err := g.tun.Read(pkt)
		if err != nil {
			if g.closed.Load() {
				return
			}
			logLimited("tunread", "gateway: tun read error: %v", err)
			time.Sleep(errorBackoff)
			continue
		}
		if n < 20 {
			continue // too short to be an IPv4 packet
		}

		// Extract destination IP from IPv4 header (bytes 16-19)
		dstIP := net.IP(pkt[16:20])

		// Find the peer with this assigned IP
		g.mu.Lock()
		var target *peer
		for _, p := range g.peers {
			if p.assignedIP.Equal(dstIP) {
				target = p
				break
			}
		}
		g.mu.Unlock()

		if target == nil {
			continue // no peer for this destination, drop
		}

		// Frame the packet
		binary.BigEndian.PutUint32(hdr, uint32(n))
		if _, err := target.conn.Write(buf[:frameHeaderSize+n]); err != nil {
			logLimited("peerwrite", "gateway: write to device=%s error: %v", target.deviceID, err)
		}
	}
}

// ---------------------------------------------------------------------------
// IP address pool
// ---------------------------------------------------------------------------

func (g *Gateway) assignIP(deviceID string) net.IP {
	g.mu.Lock()
	defer g.mu.Unlock()

	// If this device already has an IP, reuse it
	if p, ok := g.peers[deviceID]; ok {
		return p.assignedIP
	}

	_, pool, err := net.ParseCIDR(g.cfg.ClientPool)
	if err != nil {
		return nil
	}

	// Find lowest unused host address in pool
	ip := cloneIP(pool.IP)
	inc(ip) // skip network address

	used := make(map[string]bool)
	for _, p := range g.peers {
		used[p.assignedIP.String()] = true
	}

	for pool.Contains(ip) {
		if !used[ip.String()] {
			return cloneIP(ip)
		}
		inc(ip)
	}
	return nil // pool exhausted
}

func inc(ip net.IP) {
	for i := len(ip) - 1; i >= 0; i-- {
		ip[i]++
		if ip[i] != 0 {
			break
		}
	}
}

func cloneIP(ip net.IP) net.IP {
	clone := make(net.IP, len(ip))
	copy(clone, ip)
	return clone
}

// ---------------------------------------------------------------------------
// NAT setup
// ---------------------------------------------------------------------------

func (g *Gateway) setupNAT() error {
	if g.cfg.NATInterface == "" {
		log.Println("gateway: NATInterface not set, skipping NAT setup")
		return nil
	}

	tunNet := tunCIDR(g.cfg.TUNAddr)

	cmds := [][]string{
		{"iptables", "-t", "nat", "-C", "POSTROUTING", "-s", tunNet, "-o", g.cfg.NATInterface, "-j", "MASQUERADE"},
	}
	// Check if rule exists, add if not
	if err := exec.Command(cmds[0][0], cmds[0][1:]...).Run(); err != nil {
		if err := exec.Command("iptables", "-t", "nat", "-A", "POSTROUTING",
			"-s", tunNet, "-o", g.cfg.NATInterface, "-j", "MASQUERADE").Run(); err != nil {
			return fmt.Errorf("iptables MASQUERADE: %w", err)
		}
	}

	// Enable forwarding
	os.WriteFile("/proc/sys/net/ipv4/ip_forward", []byte("1"), 0644)

	log.Printf("gateway: NAT configured: %s → %s", tunNet, g.cfg.NATInterface)
	return nil
}

// tunCIDR extracts the network CIDR from an interface address.
// "10.100.0.1/16" → "10.100.0.0/16"
func tunCIDR(addr string) string {
	_, n, err := net.ParseCIDR(addr)
	if err != nil {
		return addr
	}
	return n.String()
}

func serverIP(addr string) string {
	parts := net.ParseIP(addr)
	if parts != nil {
		return parts.String()
	}
	ip, _, _ := net.ParseCIDR(addr)
	return ip.String()
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

func isHex32(s string) bool {
	if len(s) != 32 {
		return false
	}
	for _, c := range s {
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return false
		}
	}
	return true
}

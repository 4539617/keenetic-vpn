// cmd/vpn-core — VPN client core (runs on Keenetic/Entware, inside container or native)
//
// Analogous to meridian-core -mode raw
//
// Usage:
//   vpn-core -mode raw -tun vpntun0 -peer 31.77.8.233:56000 \
//            -device-id <32hex> -password-file /state/key
//
// Flow:
//   1. Read password from -password-file
//   2. Open TUN interface (-tun)
//   3. Connect to gateway (-peer) via TCP
//   4. Send JSON handshake: {version, device_id, token}
//   5. Read server response: {assigned_ip, server_ip, mtu}
//   6. Configure TUN with assigned_ip
//   7. Bidirectional packet forwarding: TUN ↔ TCP framed stream
//   8. On disconnect: re-connect with exponential backoff
package main

import (
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"strings"
	"time"

	"vpn-server/internal/tunnel"
)

const (
	frameHeaderSize = 4
	maxPacketSize   = 65535
)

// Config holds client configuration.
type Config struct {
	Mode         string // "raw" (only mode supported for now)
	TUNName      string // TUN interface name, e.g. "vpntun0"
	Peer         string // gateway host:port
	DeviceID     string // 32 hex chars
	PasswordFile string // path to file containing the session key/token
}

func main() {
	cfg := Config{}
	flag.StringVar(&cfg.Mode, "mode", "raw", "transport mode (raw)")
	flag.StringVar(&cfg.TUNName, "tun", "vpntun0", "TUN interface name")
	flag.StringVar(&cfg.Peer, "peer", "", "gateway address host:port [required]")
	flag.StringVar(&cfg.DeviceID, "device-id", "", "device identifier (32 hex chars) [required]")
	flag.StringVar(&cfg.PasswordFile, "password-file", "", "path to file containing session key [required]")
	flag.Parse()

	if cfg.Peer == "" {
		log.Fatal("vpn-core: -peer is required")
	}
	if len(cfg.DeviceID) != 32 {
		log.Fatal("vpn-core: -device-id must be 32 hex chars")
	}
	if cfg.PasswordFile == "" {
		log.Fatal("vpn-core: -password-file is required")
	}
	if cfg.Mode != "raw" {
		log.Fatalf("vpn-core: unsupported mode %q (only 'raw' supported)", cfg.Mode)
	}

	log.Printf("vpn-core: starting mode=%s tun=%s peer=%s", cfg.Mode, cfg.TUNName, cfg.Peer)

	// Open TUN (without address — address comes from server handshake)
	tun, err := tunnel.Open(cfg.TUNName, 1420)
	if err != nil {
		log.Fatalf("vpn-core: open tun: %v", err)
	}
	defer tun.Close()
	log.Printf("vpn-core: TUN opened: %s", tun.Name())

	runWithReconnect(cfg, tun)
}

// runWithReconnect connects to the gateway and restarts on failure.
func runWithReconnect(cfg Config, tun *tunnel.TUN) {
	backoff := time.Second
	maxBackoff := 60 * time.Second
	attempt := 0

	for {
		attempt++
		log.Printf("vpn-core: connecting to %s (attempt %d)", cfg.Peer, attempt)

		if err := runOnce(cfg, tun); err != nil {
			log.Printf("vpn-core: disconnected: %v (retrying in %v)", err, backoff)
		}

		time.Sleep(backoff)
		backoff *= 2
		if backoff > maxBackoff {
			backoff = maxBackoff
		}
	}
}

// runOnce establishes one connection to the gateway and forwards until error.
func runOnce(cfg Config, tun *tunnel.TUN) error {
	// Read password/token
	token, err := readToken(cfg.PasswordFile)
	if err != nil {
		return fmt.Errorf("read token: %w", err)
	}

	// Connect
	conn, err := net.DialTimeout("tcp", cfg.Peer, 15*time.Second)
	if err != nil {
		return fmt.Errorf("dial: %w", err)
	}
	defer conn.Close()

	log.Printf("vpn-core: connected to %s", cfg.Peer)

	// Send handshake
	hs, _ := json.Marshal(map[string]any{
		"version":   1,
		"device_id": cfg.DeviceID,
		"token":     token,
	})
	hs = append(hs, '\n')
	conn.SetDeadline(time.Now().Add(15 * time.Second))
	if _, err := conn.Write(hs); err != nil {
		return fmt.Errorf("handshake write: %w", err)
	}

	// Read server response
	var resp struct {
		Status     string `json:"status"`
		AssignedIP string `json:"assigned_ip"`
		ServerIP   string `json:"server_ip"`
		MTU        int    `json:"mtu"`
		Error      string `json:"error"`
	}
	dec := json.NewDecoder(io.LimitReader(conn, 4096))
	if err := dec.Decode(&resp); err != nil {
		return fmt.Errorf("handshake read: %w", err)
	}
	if resp.Status != "ok" {
		return fmt.Errorf("auth rejected: %s", resp.Error)
	}
	conn.SetDeadline(time.Time{})

	log.Printf("vpn-core: assigned IP=%s server=%s mtu=%d", resp.AssignedIP, resp.ServerIP, resp.MTU)

	// Configure TUN with assigned IP
	mtu := resp.MTU
	if mtu <= 0 {
		mtu = 1420
	}

	cidr := resp.AssignedIP + "/16" // assume /16 pool — server should send CIDR
	if strings.Contains(resp.AssignedIP, "/") {
		cidr = resp.AssignedIP
	}
	if err := tun.SetupAddr(cidr); err != nil {
		return fmt.Errorf("tun addr: %w", err)
	}
	// Add default route via TUN (all traffic through VPN)
	// Routes are managed by the entrypoint/supervisor, not here.
	// Just bring TUN up with the assigned address.

	log.Printf("vpn-core: forwarding started")

	// Bidirectional forwarding
	errCh := make(chan error, 2)

	// TUN → TCP
	go func() {
		buf := make([]byte, maxPacketSize+frameHeaderSize)
		hdr := buf[:frameHeaderSize]
		pkt := buf[frameHeaderSize:]
		for {
			n, err := tun.Read(pkt)
			if err != nil {
				errCh <- fmt.Errorf("tun read: %w", err)
				return
			}
			binary.BigEndian.PutUint32(hdr, uint32(n))
			if _, err := conn.Write(buf[:frameHeaderSize+n]); err != nil {
				errCh <- fmt.Errorf("tcp write: %w", err)
				return
			}
		}
	}()

	// TCP → TUN
	go func() {
		buf := make([]byte, maxPacketSize+frameHeaderSize)
		for {
			if _, err := io.ReadFull(conn, buf[:frameHeaderSize]); err != nil {
				errCh <- fmt.Errorf("tcp read hdr: %w", err)
				return
			}
			length := binary.BigEndian.Uint32(buf[:frameHeaderSize])
			if length == 0 || length > maxPacketSize {
				errCh <- fmt.Errorf("invalid frame length %d", length)
				return
			}
			pkt := buf[frameHeaderSize : frameHeaderSize+length]
			if _, err := io.ReadFull(conn, pkt); err != nil {
				errCh <- fmt.Errorf("tcp read pkt: %w", err)
				return
			}
			if _, err := tun.Write(pkt[:length]); err != nil {
				errCh <- fmt.Errorf("tun write: %w", err)
				return
			}
		}
	}()

	return <-errCh
}

// readToken reads the session token from a file, stripping whitespace.
func readToken(path string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	token := strings.TrimSpace(string(data))
	if token == "" {
		return "", fmt.Errorf("token file is empty")
	}
	return token, nil
}

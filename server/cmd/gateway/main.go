// cmd/gateway — VPN gateway server
// Accepts client connections, forwards packets via TUN, NATs to internet.
package main

import (
	"flag"
	"log"
	"os"
	"os/signal"
	"syscall"

	"vpn-server/internal/gateway"
)

func main() {
	var (
		listen     = flag.String("listen", ":56000", "TCP listen address for client connections")
		tunName    = flag.String("tun", "wdttraw0", "TUN interface name")
		tunAddr    = flag.String("tun-addr", "10.100.0.1/16", "Server TUN address (CIDR)")
		clientPool = flag.String("pool", "10.100.1.0/24", "Client IP address pool")
		tunMTU     = flag.Int("mtu", 1420, "TUN MTU")
		natIface   = flag.String("nat-iface", "", "Outbound NAT interface (e.g. eth0)")
		apiURL     = flag.String("api-url", "", "VPN API server URL for token validation (optional)")
	)
	flag.Parse()

	if os.Getuid() != 0 {
		log.Fatal("gateway must run as root (needs TUN access)")
	}

	// Token validator: in production, call the API server to verify tokens.
	// For now: accept all tokens if api-url is not set.
	var validateToken func(deviceID, token string) bool
	if *apiURL != "" {
		validateToken = makeAPIValidator(*apiURL)
	}

	cfg := gateway.Config{
		ListenAddr:    *listen,
		TUNName:       *tunName,
		TUNAddr:       *tunAddr,
		TUNMTU:        *tunMTU,
		ClientPool:    *clientPool,
		NATInterface:  *natIface,
		ValidateToken: validateToken,
	}

	gw, err := gateway.New(cfg)
	if err != nil {
		log.Fatalf("gateway init: %v", err)
	}

	// Handle Ctrl-C / SIGTERM
	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-sigCh
		log.Println("gateway: shutting down...")
		gw.Close()
	}()

	log.Printf("gateway: starting (listen=%s tun=%s pool=%s)", *listen, *tunName, *clientPool)
	if err := gw.Run(); err != nil {
		log.Fatalf("gateway: %v", err)
	}
}

// makeAPIValidator returns a token validator that calls the API server.
// In a real system this would call POST /v1/validate-token or similar.
func makeAPIValidator(apiURL string) func(string, string) bool {
	return func(deviceID, token string) bool {
		// TODO: implement HTTP call to apiURL to validate token
		// For now: accept non-empty tokens
		return len(token) >= 16 && len(deviceID) == 32
	}
}

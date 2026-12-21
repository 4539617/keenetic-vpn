package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"strings"
	"time"

	"vpn-server/internal/db"
)

// ---------------------------------------------------------------------------
// Config
// ---------------------------------------------------------------------------

type Config struct {
	Listen    string // ":443" or "0.0.0.0:8080"
	DBPath    string // path to SQLite file
	AdminKey  string // shared secret for admin endpoints
	PeerAddr  string // primary gateway host:port  (e.g. "31.77.8.233:56000")
	RelayAddr string // fallback relay host:port   (e.g. "138.124.78.252:56004")
	TokenTTL  time.Duration
}

// ---------------------------------------------------------------------------
// Server
// ---------------------------------------------------------------------------

type Server struct {
	cfg Config
	db  *db.DB
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

func randHex(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func writeError(w http.ResponseWriter, code int, msg string) {
	writeJSON(w, code, map[string]string{"error": msg})
}

// ---------------------------------------------------------------------------
// Handlers
// ---------------------------------------------------------------------------

// GET /v1/health
func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{
		"status":  "ok",
		"version": "1",
		"ts":      time.Now().UTC().Format(time.RFC3339),
	})
}

// POST /v1/key
// Body: {"password":"<key>","device_id":"<32hex>","hw_id":"<32hex>"}
// Response: {"key":"<opaque session key>","peer":"<host:port>","expires_at":"<RFC3339>"}
func (s *Server) handleKey(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}

	var req struct {
		Password string `json:"password"`
		DeviceID string `json:"device_id"`
		HwID     string `json:"hw_id"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON")
		return
	}

	// Validate fields
	if len(req.Password) < 8 {
		writeError(w, http.StatusBadRequest, "password too short")
		return
	}
	if !isHex32(req.DeviceID) {
		writeError(w, http.StatusBadRequest, "device_id must be 32 hex chars")
		return
	}

	// Look up the activation key
	key, err := s.db.LookupKey(req.Password)
	if err != nil {
		log.Printf("key lookup error: %v", err)
		writeError(w, http.StatusInternalServerError, "internal error")
		return
	}
	if key == nil {
		writeError(w, http.StatusForbidden, "invalid activation key")
		return
	}
	if key.Revoked {
		writeError(w, http.StatusForbidden, "key revoked")
		return
	}
	if key.ExpiresAt != nil && time.Now().After(*key.ExpiresAt) {
		writeError(w, http.StatusForbidden, "key expired")
		return
	}

	// Bind device on first use, or verify binding
	if key.DeviceID == "" {
		// First activation: bind this device
		if err := s.db.BindDevice(key.ID, req.DeviceID, req.HwID); err != nil {
			// Race condition or already bound to another device
			log.Printf("bind device failed: %v", err)
			writeError(w, http.StatusForbidden, "FATAL_BOUND_OTHER")
			return
		}
		log.Printf("key %d bound to device %s", key.ID, req.DeviceID)
	} else if key.DeviceID != req.DeviceID {
		writeError(w, http.StatusForbidden, "FATAL_BOUND_OTHER")
		return
	}

	// Issue a session token (opaque, used by /v1/relay-links)
	sessionToken := randHex(32)
	expiresAt := time.Now().Add(s.cfg.TokenTTL)

	if err := s.db.CreateSession(
		key.ID, req.DeviceID, sessionToken, "raw",
		s.cfg.PeerAddr, s.cfg.RelayAddr, s.cfg.TokenTTL,
	); err != nil {
		log.Printf("create session error: %v", err)
		writeError(w, http.StatusInternalServerError, "internal error")
		return
	}

	log.Printf("key %d authorized: device=%s token=%s...", key.ID, req.DeviceID, sessionToken[:8])

	writeJSON(w, http.StatusOK, map[string]any{
		"key":        sessionToken,
		"peer":       s.cfg.PeerAddr,
		"relay":      s.cfg.RelayAddr,
		"expires_at": expiresAt.UTC().Format(time.RFC3339),
	})
}

// POST /v1/relay-links
// Body: {"key":"<session token>","device_id":"<32hex>"}
// Response: {"peer":"<host:port>","relay":"<host:port>","token":"<transport token>","transport":"raw"}
//
// In the original Meridian this returns VK access tokens and DION room IDs.
// Here we return a plain peer address + a short-lived transport token.
func (s *Server) handleRelayLinks(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}

	var req struct {
		Key      string `json:"key"`
		DeviceID string `json:"device_id"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON")
		return
	}
	if req.Key == "" || req.DeviceID == "" {
		writeError(w, http.StatusBadRequest, "key and device_id required")
		return
	}

	// In a real system: validate the session token against DB.
	// For now: verify token length and device_id format.
	if len(req.Key) < 16 {
		writeError(w, http.StatusForbidden, "invalid session key")
		return
	}
	if !isHex32(req.DeviceID) {
		writeError(w, http.StatusBadRequest, "invalid device_id")
		return
	}

	// Issue fresh transport token for this session
	transportToken := randHex(32)
	expiresAt := time.Now().Add(s.cfg.TokenTTL)

	log.Printf("relay-links: device=%s token=%s...", req.DeviceID, transportToken[:8])

	writeJSON(w, http.StatusOK, map[string]any{
		"peer":       s.cfg.PeerAddr,
		"relay":      s.cfg.RelayAddr,
		"token":      transportToken,
		"transport":  "raw",
		"expires_at": expiresAt.UTC().Format(time.RFC3339),
	})
}

// ---------------------------------------------------------------------------
// Admin endpoints (protected by X-Admin-Key header)
// ---------------------------------------------------------------------------

// POST /admin/keys — create activation key
// Body: {"password":"<key>","expires_in":"720h"} (expires_in optional)
func (s *Server) handleAdminCreateKey(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}
	if s.cfg.AdminKey != "" && r.Header.Get("X-Admin-Key") != s.cfg.AdminKey {
		writeError(w, http.StatusForbidden, "invalid admin key")
		return
	}

	var req struct {
		Password  string `json:"password"`
		ExpiresIn string `json:"expires_in"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid JSON")
		return
	}

	// Auto-generate password if not provided
	if req.Password == "" {
		req.Password = randHex(16)
	}

	var expiresAt *time.Time
	if req.ExpiresIn != "" {
		d, err := time.ParseDuration(req.ExpiresIn)
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid expires_in duration")
			return
		}
		t := time.Now().Add(d)
		expiresAt = &t
	}

	key, err := s.db.CreateKey(req.Password, expiresAt)
	if err != nil {
		log.Printf("create key error: %v", err)
		if strings.Contains(err.Error(), "UNIQUE constraint") {
			writeError(w, http.StatusConflict, "password already exists")
			return
		}
		writeError(w, http.StatusInternalServerError, "internal error")
		return
	}

	log.Printf("created key id=%d password=%s", key.ID, key.Password)

	resp := map[string]any{
		"id":         key.ID,
		"password":   key.Password,
		"created_at": key.CreatedAt.Format(time.RFC3339),
	}
	if expiresAt != nil {
		resp["expires_at"] = expiresAt.Format(time.RFC3339)
	}
	writeJSON(w, http.StatusCreated, resp)
}

// ---------------------------------------------------------------------------
// Middleware
// ---------------------------------------------------------------------------

func loggingMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		next.ServeHTTP(w, r)
		log.Printf("%s %s %s %v", r.RemoteAddr, r.Method, r.URL.Path, time.Since(start))
	})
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

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

func main() {
	var (
		listen    = flag.String("listen", ":8443", "listen address")
		dbPath    = flag.String("db", "/var/lib/vpn-api/keys.db", "SQLite database path")
		adminKey  = flag.String("admin-key", "", "admin API secret (empty = disable admin endpoints)")
		peer      = flag.String("peer", "", "primary VPN gateway host:port  [required]")
		relay     = flag.String("relay", "", "fallback relay host:port")
		tokenTTL  = flag.Duration("token-ttl", 24*time.Hour, "session token TTL")
	)
	flag.Parse()

	if *peer == "" {
		if v := os.Getenv("VPN_PEER"); v != "" {
			*peer = v
		} else {
			fmt.Fprintln(os.Stderr, "error: -peer is required")
			flag.Usage()
			os.Exit(1)
		}
	}

	// Open database
	database, err := db.Open(*dbPath)
	if err != nil {
		log.Fatalf("db: %v", err)
	}
	defer database.Close()

	srv := &Server{
		cfg: Config{
			Listen:    *listen,
			DBPath:    *dbPath,
			AdminKey:  *adminKey,
			PeerAddr:  *peer,
			RelayAddr: *relay,
			TokenTTL:  *tokenTTL,
		},
		db: database,
	}

	mux := http.NewServeMux()

	// Public API
	mux.HandleFunc("/v1/health",      srv.handleHealth)
	mux.HandleFunc("/v1/key",         srv.handleKey)
	mux.HandleFunc("/v1/relay-links", srv.handleRelayLinks)

	// Admin API
	if *adminKey != "" || os.Getenv("VPN_ADMIN_OPEN") == "1" {
		mux.HandleFunc("/admin/keys", srv.handleAdminCreateKey)
		log.Println("Admin endpoints enabled")
	}

	handler := loggingMiddleware(mux)

	log.Printf("VPN API server starting: listen=%s peer=%s relay=%s", *listen, *peer, *relay)
	if err := http.ListenAndServe(*listen, handler); err != nil {
		log.Fatalf("server: %v", err)
	}
}

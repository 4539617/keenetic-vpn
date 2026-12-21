package model

import "time"

// Key represents an activation key record in the database.
type Key struct {
	ID         int64
	Password   string    // activation key/password provided by user
	DeviceID   string    // SHA256(meridian-device-v1:<mac>)[:32] — set on first use
	HwID       string    // SHA256(meridian-hw-v1:<mac>)[:32]
	CreatedAt  time.Time
	ActivatedAt *time.Time
	ExpiresAt  *time.Time
	Revoked    bool
	Meta       string    // JSON blob for extra fields (plan, etc.)
}

// RelayLink holds transport connection info returned to clients.
type RelayLink struct {
	Peer      string // primary gateway host:port
	Relay     string // fallback relay host:port
	Token     string // opaque transport token (VK access_token style)
	Transport string // transport type: "raw", "wdtt-wrap", etc.
	ExpiresAt time.Time
}

package db

import (
	"database/sql"
	"fmt"
	"time"

	_ "github.com/mattn/go-sqlite3"
	"vpn-server/internal/model"
)

// DB wraps an SQLite connection with our schema.
type DB struct {
	conn *sql.DB
}

// Open opens (or creates) the SQLite database at the given path.
func Open(path string) (*DB, error) {
	conn, err := sql.Open("sqlite3", path+"?_journal_mode=WAL&_busy_timeout=5000")
	if err != nil {
		return nil, fmt.Errorf("open db: %w", err)
	}
	conn.SetMaxOpenConns(1) // SQLite: one writer
	d := &DB{conn: conn}
	if err := d.migrate(); err != nil {
		conn.Close()
		return nil, fmt.Errorf("migrate db: %w", err)
	}
	return d, nil
}

func (d *DB) Close() error { return d.conn.Close() }

// migrate creates tables if they don't exist.
func (d *DB) migrate() error {
	_, err := d.conn.Exec(`
CREATE TABLE IF NOT EXISTS keys (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    password     TEXT    NOT NULL UNIQUE,
    device_id    TEXT    NOT NULL DEFAULT '',
    hw_id        TEXT    NOT NULL DEFAULT '',
    created_at   INTEGER NOT NULL,
    activated_at INTEGER,
    expires_at   INTEGER,
    revoked      INTEGER NOT NULL DEFAULT 0,
    meta         TEXT    NOT NULL DEFAULT '{}'
);
CREATE INDEX IF NOT EXISTS idx_keys_password  ON keys(password);
CREATE INDEX IF NOT EXISTS idx_keys_device_id ON keys(device_id);

CREATE TABLE IF NOT EXISTS relay_sessions (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    key_id     INTEGER NOT NULL REFERENCES keys(id),
    device_id  TEXT    NOT NULL,
    token      TEXT    NOT NULL,
    transport  TEXT    NOT NULL DEFAULT 'raw',
    peer       TEXT    NOT NULL,
    relay      TEXT    NOT NULL DEFAULT '',
    issued_at  INTEGER NOT NULL,
    expires_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_sessions_device ON relay_sessions(device_id);
`)
	return err
}

// -------------------------------------------------------------------------
// Key management
// -------------------------------------------------------------------------

// CreateKey inserts a new activation key (admin operation).
func (d *DB) CreateKey(password string, expiresAt *time.Time) (*model.Key, error) {
	now := time.Now().UTC()
	var expiresUnix *int64
	if expiresAt != nil {
		v := expiresAt.Unix()
		expiresUnix = &v
	}
	res, err := d.conn.Exec(
		`INSERT INTO keys (password, created_at, expires_at) VALUES (?, ?, ?)`,
		password, now.Unix(), expiresUnix,
	)
	if err != nil {
		return nil, fmt.Errorf("create key: %w", err)
	}
	id, _ := res.LastInsertId()
	return &model.Key{
		ID:        id,
		Password:  password,
		CreatedAt: now,
		ExpiresAt: expiresAt,
	}, nil
}

// LookupKey finds a key by password (activation string).
func (d *DB) LookupKey(password string) (*model.Key, error) {
	row := d.conn.QueryRow(
		`SELECT id, password, device_id, hw_id, created_at, activated_at, expires_at, revoked, meta
		 FROM keys WHERE password = ?`, password,
	)
	return scanKey(row)
}

// LookupKeyByDeviceID finds a key bound to a specific device.
func (d *DB) LookupKeyByDeviceID(deviceID string) (*model.Key, error) {
	row := d.conn.QueryRow(
		`SELECT id, password, device_id, hw_id, created_at, activated_at, expires_at, revoked, meta
		 FROM keys WHERE device_id = ? AND device_id != ''`, deviceID,
	)
	return scanKey(row)
}

// BindDevice sets device_id and hw_id on a key (first activation).
func (d *DB) BindDevice(keyID int64, deviceID, hwID string) error {
	now := time.Now().UTC().Unix()
	res, err := d.conn.Exec(
		`UPDATE keys SET device_id=?, hw_id=?, activated_at=? WHERE id=? AND device_id=''`,
		deviceID, hwID, now, keyID,
	)
	if err != nil {
		return fmt.Errorf("bind device: %w", err)
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return fmt.Errorf("key already bound to a different device")
	}
	return nil
}

// -------------------------------------------------------------------------
// Relay sessions
// -------------------------------------------------------------------------

// CreateSession records a new relay session and returns the token.
func (d *DB) CreateSession(keyID int64, deviceID, token, transport, peer, relay string, ttl time.Duration) error {
	now := time.Now().UTC()
	_, err := d.conn.Exec(
		`INSERT INTO relay_sessions (key_id, device_id, token, transport, peer, relay, issued_at, expires_at)
		 VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
		keyID, deviceID, token, transport, peer, relay, now.Unix(), now.Add(ttl).Unix(),
	)
	return err
}

// -------------------------------------------------------------------------
// Helpers
// -------------------------------------------------------------------------

func scanKey(row *sql.Row) (*model.Key, error) {
	var k model.Key
	var createdUnix int64
	var activatedUnix, expiresUnix *int64
	var revoked int

	err := row.Scan(
		&k.ID, &k.Password, &k.DeviceID, &k.HwID,
		&createdUnix, &activatedUnix, &expiresUnix, &revoked, &k.Meta,
	)
	if err == sql.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("scan key: %w", err)
	}
	k.CreatedAt = time.Unix(createdUnix, 0).UTC()
	if activatedUnix != nil {
		t := time.Unix(*activatedUnix, 0).UTC()
		k.ActivatedAt = &t
	}
	if expiresUnix != nil {
		t := time.Unix(*expiresUnix, 0).UTC()
		k.ExpiresAt = &t
	}
	k.Revoked = revoked != 0
	return &k, nil
}

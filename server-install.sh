#!/bin/sh
# server-install.sh — установка VPN сервера (API + Gateway) на VPS
#
# Использование:
#   curl -fsSL https://raw.githubusercontent.com/YOUR/REPO/main/server-install.sh | sh
#   # или с параметрами:
#   curl -fsSL https://raw.githubusercontent.com/YOUR/REPO/main/server-install.sh | \
#     sh -s -- --peer-port 56000 --api-port 8443 --relay-port 56004
#
# Поддерживаемые ОС:
#   Ubuntu 20.04/22.04/24.04, Debian 11/12, CentOS/RHEL 8/9
# Поддерживаемые архитектуры:
#   amd64 (x86_64), arm64

set -e

##############################################################################
# DEFAULTS (can be overridden via CLI flags)
##############################################################################
GITHUB_REPO="4539617/keenetic-vpn"
GITHUB_BRANCH="main"
INSTALL_DIR="/opt/vpn-server"
DATA_DIR="/var/lib/vpn-server"
LOG_DIR="/var/log/vpn-server"
RUN_DIR="/run/vpn-server"
SYSTEMD_DIR="/etc/systemd/system"

API_LISTEN_PORT=8443
GATEWAY_LISTEN_PORT=56000
RELAY_LISTEN_PORT=56004           # второй gateway (relay), опционально
SKIP_NGINX=0                      # 1 — не устанавливать/не трогать nginx (если уже занят)
TUN_NAME="wdttraw0"
TUN_ADDR="10.100.0.1/16"
CLIENT_POOL="10.100.1.0/24"
TUN_MTU=1420

SKIP_FIREWALL=0
SKIP_BUILD=0                      # 1 — использовать скачанные бинари вместо сборки из исходников
ADMIN_KEY=""                      # если пусто — генерируется автоматически

##############################################################################
# COLORS
##############################################################################
if [ -t 1 ]; then
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
    BLUE='\033[0;34m'; BOLD='\033[1m'; NC='\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; BLUE=''; BOLD=''; NC=''
fi

log()  { printf "${GREEN}[+]${NC} %s\n" "$*"; }
info() { printf "${BLUE}[*]${NC} %s\n" "$*"; }
warn() { printf "${YELLOW}[!]${NC} %s\n" "$*"; }
die()  { printf "${RED}[✗]${NC} %s\n" "$*" >&2; exit 1; }
step() { printf "\n${BOLD}━━━ %s${NC}\n" "$*"; }

##############################################################################
# PARSE ARGS
##############################################################################
while [ $# -gt 0 ]; do
    case "$1" in
        --api-port)      API_LISTEN_PORT="$2";     shift 2 ;;
        --peer-port)     GATEWAY_LISTEN_PORT="$2"; shift 2 ;;
        --relay-port)    RELAY_LISTEN_PORT="$2";   shift 2 ;;
        --tun-addr)      TUN_ADDR="$2";            shift 2 ;;
        --pool)          CLIENT_POOL="$2";         shift 2 ;;
        --admin-key)     ADMIN_KEY="$2";           shift 2 ;;
        --install-dir)   INSTALL_DIR="$2";         shift 2 ;;
        --skip-firewall) SKIP_FIREWALL=1;          shift ;;
        --skip-build)    SKIP_BUILD=1;             shift ;;
        --skip-nginx)    SKIP_NGINX=1;             shift ;;
        --repo)          GITHUB_REPO="$2";         shift 2 ;;
        --branch)        GITHUB_BRANCH="$2";       shift 2 ;;
        -h|--help)
            echo "Usage: $0 [options]"
            echo "  --api-port PORT      API server port (default: 8443)"
            echo "  --peer-port PORT     Gateway port (default: 56000)"
            echo "  --relay-port PORT    Relay gateway port (default: 56004)"
            echo "  --tun-addr CIDR      TUN address (default: 10.100.0.1/16)"
            echo "  --pool CIDR          Client IP pool (default: 10.100.1.0/24)"
            echo "  --admin-key KEY      Admin API key (default: auto-generated)"
            echo "  --install-dir DIR    Installation directory (default: /opt/vpn-server)"
            echo "  --skip-firewall      Do not configure firewall"
            echo "  --skip-build         Use pre-built binaries from releases"
            echo "  --repo USER/REPO     GitHub repository"
            echo "  --branch BRANCH      GitHub branch (default: main)"
            exit 0
            ;;
        *) die "Unknown option: $1" ;;
    esac
done

##############################################################################
# PRE-FLIGHT CHECKS
##############################################################################
step "Pre-flight checks"

[ "$(id -u)" -eq 0 ] || die "Must be run as root"

# Detect OS
if [ -f /etc/os-release ]; then
    . /etc/os-release
    OS_ID="$ID"
    OS_VERSION="$VERSION_ID"
else
    die "Cannot detect OS (/etc/os-release not found)"
fi

case "$OS_ID" in
    ubuntu|debian)  PKG_MGR="apt" ;;
    centos|rhel|rocky|almalinux) PKG_MGR="yum" ;;
    fedora)         PKG_MGR="dnf" ;;
    *) warn "Unknown OS: $OS_ID — will try apt/yum" ;;
esac

# Detect architecture
ARCH=$(uname -m)
case "$ARCH" in
    x86_64)  GOARCH="amd64" ;;
    aarch64) GOARCH="arm64" ;;
    *) die "Unsupported architecture: $ARCH" ;;
esac

log "OS: $OS_ID $OS_VERSION  arch: $ARCH ($GOARCH)"

# Detect WAN interface
WAN_IFACE=$(ip route show default | awk '/^default/ {print $5}' | head -1)
[ -n "$WAN_IFACE" ] || die "Cannot detect WAN interface"
SERVER_IP=$(ip route get 1.1.1.1 | awk '/src/ {for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -1)
log "WAN interface: $WAN_IFACE  server IP: $SERVER_IP"

##############################################################################
# INSTALL DEPENDENCIES
##############################################################################
step "Installing dependencies"

install_deps_apt() {
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq \
        curl wget git ca-certificates \
        iptables iproute2 \
        golang-go \
        gcc musl-tools \
        sqlite3 \
        jq \
        2>/dev/null || true
    # Go might be old in apt — install from official if < 1.21
    if ! go version 2>/dev/null | grep -qE 'go1\.(2[1-9]|[3-9][0-9])'; then
        install_go_official
    fi
}

install_deps_yum() {
    yum install -y -q \
        curl wget git ca-certificates \
        iptables iproute \
        gcc \
        sqlite \
        jq \
        2>/dev/null || true
    install_go_official
}

install_go_official() {
    local go_version="1.22.3"
    local go_arch="$GOARCH"
    local go_tarball="go${go_version}.linux-${go_arch}.tar.gz"
    local go_url="https://go.dev/dl/${go_tarball}"

    if go version 2>/dev/null | grep -qE 'go1\.(2[1-9]|[3-9][0-9])'; then
        log "Go already up to date: $(go version)"
        return
    fi

    info "Installing Go ${go_version}..."
    rm -rf /usr/local/go
    curl -fsSL "$go_url" -o "/tmp/$go_tarball"
    tar -C /usr/local -xzf "/tmp/$go_tarball"
    rm -f "/tmp/$go_tarball"

    # Add to PATH for this session
    export PATH="/usr/local/go/bin:$PATH"

    # Persist PATH
    if ! grep -q '/usr/local/go/bin' /etc/profile.d/go.sh 2>/dev/null; then
        echo 'export PATH="/usr/local/go/bin:$PATH"' > /etc/profile.d/go.sh
    fi
    log "Go installed: $(go version)"
}

case "$PKG_MGR" in
    apt) install_deps_apt ;;
    yum|dnf) install_deps_yum ;;
esac

export PATH="/usr/local/go/bin:$PATH"
command -v go >/dev/null || die "Go not found after install"
log "Go: $(go version)"

##############################################################################
# CREATE DIRECTORIES & USER
##############################################################################
step "Creating directories and service user"

mkdir -p "$INSTALL_DIR/bin" "$DATA_DIR" "$LOG_DIR" "$RUN_DIR"

# Create dedicated non-root user (gateway needs root for TUN, runs as root)
# API server can run as unprivileged user
if ! id vpn-api >/dev/null 2>&1; then
    useradd -r -s /bin/false -d "$DATA_DIR" -c "VPN API service" vpn-api
    log "Created user: vpn-api"
fi

chown vpn-api:vpn-api "$DATA_DIR" "$LOG_DIR"
chmod 750 "$DATA_DIR" "$LOG_DIR"

##############################################################################
# BUILD OR DOWNLOAD BINARIES
##############################################################################
step "Building server binaries"

SOURCE_DIR="/tmp/vpn-server-src"

clone_or_update_repo() {
    if [ -d "$SOURCE_DIR/.git" ]; then
        info "Updating existing source..."
        git -C "$SOURCE_DIR" pull -q
    else
        info "Cloning https://github.com/$GITHUB_REPO ..."
        git clone -q --depth=1 --branch "$GITHUB_BRANCH" \
            "https://github.com/$GITHUB_REPO" "$SOURCE_DIR"
    fi
}

build_binaries() {
    clone_or_update_repo

    local server_dir="$SOURCE_DIR/keenetic/server"
    [ -d "$server_dir" ] || die "keenetic/server not found in repo"

    info "Building vpn-api..."
    (
        cd "$server_dir"
        # sqlite3 requires CGO; use static musl build if available
        if command -v musl-gcc >/dev/null 2>&1; then
            CC=musl-gcc CGO_ENABLED=1 go build \
                -ldflags="-s -w -linkmode external -extldflags '-static'" \
                -o "$INSTALL_DIR/bin/vpn-api" ./cmd/api
        else
            CGO_ENABLED=1 go build \
                -ldflags="-s -w" \
                -o "$INSTALL_DIR/bin/vpn-api" ./cmd/api
        fi
    )
    log "Built: $INSTALL_DIR/bin/vpn-api"

    info "Building vpn-gateway..."
    (
        cd "$server_dir"
        CGO_ENABLED=0 go build \
            -ldflags="-s -w" \
            -o "$INSTALL_DIR/bin/vpn-gateway" ./cmd/gateway
    )
    log "Built: $INSTALL_DIR/bin/vpn-gateway"

    # Cross-compile vpn-core for client targets
    info "Cross-compiling vpn-core for client architectures..."
    (
        cd "$server_dir"
        for target_arch in amd64 arm64 arm mips mipsle; do
            local goarm=""
            [ "$target_arch" = "arm" ] && goarm="GOARM=7"
            eval "CGO_ENABLED=0 GOOS=linux GOARCH=$target_arch $goarm \
                go build -ldflags='-s -w' \
                -o '$INSTALL_DIR/bin/vpn-core-$target_arch' ./cmd/vpn-core" \
                && log "  vpn-core-$target_arch OK" \
                || warn "  vpn-core-$target_arch FAILED (skipped)"
        done
    )

    # Compute SHA256SUMS for client downloads
    (
        cd "$INSTALL_DIR/bin"
        sha256sum vpn-core-* > SHA256SUMS 2>/dev/null || true
    )
    log "SHA256SUMS written"
}

if [ "$SKIP_BUILD" -eq 1 ]; then
    warn "--skip-build: expecting pre-built binaries in $INSTALL_DIR/bin/"
    [ -x "$INSTALL_DIR/bin/vpn-api" ]     || die "vpn-api not found"
    [ -x "$INSTALL_DIR/bin/vpn-gateway" ] || die "vpn-gateway not found"
else
    build_binaries
fi

chmod 755 "$INSTALL_DIR/bin/"*

##############################################################################
# GENERATE ADMIN KEY
##############################################################################
step "Generating secrets"

if [ -z "$ADMIN_KEY" ]; then
    ADMIN_KEY=$(head -c 32 /dev/urandom | od -A n -t x1 | tr -d ' \n' | head -c 64)
    log "Generated admin key: $ADMIN_KEY"
fi

# Save to config file (readable only by root and vpn-api)
CONFIG_FILE="$DATA_DIR/server.conf"
if [ ! -f "$CONFIG_FILE" ]; then
    cat > "$CONFIG_FILE" << CONF_EOF
# VPN Server configuration
# Generated by server-install.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ)

API_LISTEN=":${API_LISTEN_PORT}"
GATEWAY_LISTEN=":${GATEWAY_LISTEN_PORT}"
RELAY_LISTEN=":${RELAY_LISTEN_PORT}"
TUN_NAME="${TUN_NAME}"
TUN_ADDR="${TUN_ADDR}"
CLIENT_POOL="${CLIENT_POOL}"
TUN_MTU="${TUN_MTU}"
WAN_IFACE="${WAN_IFACE}"
ADMIN_KEY="${ADMIN_KEY}"
DB_PATH="${DATA_DIR}/keys.db"
CONF_EOF
    chown vpn-api:vpn-api "$CONFIG_FILE"
    chmod 640 "$CONFIG_FILE"
    log "Config written: $CONFIG_FILE"
else
    info "Config already exists, loading: $CONFIG_FILE"
    . "$CONFIG_FILE"
fi

##############################################################################
# SYSTEMD UNITS
##############################################################################
step "Installing systemd services"

# --- vpn-api.service ---
cat > "$SYSTEMD_DIR/vpn-api.service" << UNIT_EOF
[Unit]
Description=VPN API Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=vpn-api
Group=vpn-api
EnvironmentFile=${DATA_DIR}/server.conf
ExecStart=${INSTALL_DIR}/bin/vpn-api \\
    -listen \${API_LISTEN} \\
    -db \${DB_PATH} \\
    -peer 127.0.0.1:\${GATEWAY_LISTEN##*:} \\
    -relay 127.0.0.1:\${RELAY_LISTEN##*:} \\
    -admin-key \${ADMIN_KEY} \\
    -token-ttl 24h
Restart=on-failure
RestartSec=5s
StandardOutput=append:${LOG_DIR}/api.log
StandardError=append:${LOG_DIR}/api.log

# Hardening
NoNewPrivileges=yes
ProtectSystem=strict
ReadWritePaths=${DATA_DIR} ${LOG_DIR}
PrivateTmp=yes
ProtectHome=yes

[Install]
WantedBy=multi-user.target
UNIT_EOF

log "Installed: vpn-api.service"

# --- vpn-gateway.service ---
cat > "$SYSTEMD_DIR/vpn-gateway.service" << UNIT_EOF
[Unit]
Description=VPN Gateway
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
EnvironmentFile=${DATA_DIR}/server.conf
ExecStartPre=/bin/sh -c 'echo 1 > /proc/sys/net/ipv4/ip_forward'
ExecStart=${INSTALL_DIR}/bin/vpn-gateway \\
    -listen \${GATEWAY_LISTEN} \\
    -tun \${TUN_NAME} \\
    -tun-addr \${TUN_ADDR} \\
    -pool \${CLIENT_POOL} \\
    -mtu \${TUN_MTU} \\
    -nat-iface \${WAN_IFACE}
ExecStop=/bin/sh -c 'ip link del \${TUN_NAME} 2>/dev/null || true'
Restart=on-failure
RestartSec=5s
StandardOutput=append:${LOG_DIR}/gateway.log
StandardError=append:${LOG_DIR}/gateway.log

# TUN access requires AmbientCapabilities
AmbientCapabilities=CAP_NET_ADMIN
CapabilityBoundingSet=CAP_NET_ADMIN

[Install]
WantedBy=multi-user.target
UNIT_EOF

log "Installed: vpn-gateway.service"

# --- vpn-relay.service (второй gateway на резервном порту) ---
cat > "$SYSTEMD_DIR/vpn-relay.service" << UNIT_EOF
[Unit]
Description=VPN Relay Gateway (fallback)
After=vpn-gateway.service
Wants=network-online.target

[Service]
Type=simple
User=root
EnvironmentFile=${DATA_DIR}/server.conf
ExecStart=${INSTALL_DIR}/bin/vpn-gateway \\
    -listen \${RELAY_LISTEN} \\
    -tun ${TUN_NAME}r \\
    -tun-addr 10.101.0.1/16 \\
    -pool 10.101.1.0/24 \\
    -mtu \${TUN_MTU} \\
    -nat-iface \${WAN_IFACE}
ExecStop=/bin/sh -c 'ip link del ${TUN_NAME}r 2>/dev/null || true'
Restart=on-failure
RestartSec=10s
StandardOutput=append:${LOG_DIR}/relay.log
StandardError=append:${LOG_DIR}/relay.log
AmbientCapabilities=CAP_NET_ADMIN
CapabilityBoundingSet=CAP_NET_ADMIN

[Install]
WantedBy=multi-user.target
UNIT_EOF

log "Installed: vpn-relay.service"

# Reload systemd and enable services
systemctl daemon-reload
systemctl enable vpn-api vpn-gateway vpn-relay
log "Services enabled"

##############################################################################
# FILE SERVER (раздача бинарей vpn-core клиентам)
##############################################################################
step "Setting up binary file server"

BIN_SERVE_DIR="$INSTALL_DIR/bin"

# Write version file
echo "1" > "$BIN_SERVE_DIR/VERSION"

if [ "$SKIP_NGINX" -eq 1 ]; then
    warn "--skip-nginx: skipping file server setup"
    warn "Binaries available at: $BIN_SERVE_DIR"
    warn "Serve them manually, e.g.: python3 -m http.server 8080 --directory $BIN_SERVE_DIR"
else
    # Check if nginx already listens on 8080 (from another service)
    if ss -tlnp 2>/dev/null | grep -q ':8080 ' || netstat -tlnp 2>/dev/null | grep -q ':8080 '; then
        warn "Port 8080 already in use — skipping nginx file server (use --skip-nginx to suppress)"
        warn "Binaries available at: $BIN_SERVE_DIR"
    elif command -v nginx >/dev/null 2>&1 || \
       { [ "$PKG_MGR" = "apt" ] && apt-get install -y -qq nginx 2>/dev/null; } || \
       { [ "$PKG_MGR" != "apt" ] && yum install -y -q nginx 2>/dev/null; }; then

        NGINX_CONF="/etc/nginx/sites-available/vpn-files"
        mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled

        cat > "$NGINX_CONF" << NGINX_EOF
server {
    listen 8080;
    server_name _;

    location /bin/ {
        alias ${BIN_SERVE_DIR}/;
        autoindex off;
    }

    location = /health {
        return 200 'ok\n';
        add_header Content-Type text/plain;
    }
}
NGINX_EOF

        ln -sf "$NGINX_CONF" /etc/nginx/sites-enabled/vpn-files 2>/dev/null || true
        # Only remove default if it conflicts on port 8080
        if grep -r 'listen 8080' /etc/nginx/sites-enabled/default 2>/dev/null; then
            rm -f /etc/nginx/sites-enabled/default
        fi
        nginx -t 2>/dev/null && systemctl reload-or-restart nginx \
            && log "nginx file server configured on :8080" \
            || warn "nginx config test failed — check /etc/nginx/sites-available/vpn-files"
    else
        warn "nginx not available — no binary file server installed"
        warn "Binaries at: $BIN_SERVE_DIR"
    fi
fi

##############################################################################
# FIREWALL
##############################################################################
step "Configuring firewall"

if [ "$SKIP_FIREWALL" -eq 1 ]; then
    warn "--skip-firewall: skipping firewall configuration"
else
    configure_firewall_iptables() {
        # NAT for TUN (already done by gateway itself, but add persistent rule)
        iptables -t nat -C POSTROUTING -s 10.100.0.0/16 -o "$WAN_IFACE" -j MASQUERADE 2>/dev/null \
            || iptables -t nat -A POSTROUTING -s 10.100.0.0/16 -o "$WAN_IFACE" -j MASQUERADE
        iptables -t nat -C POSTROUTING -s 10.101.0.0/16 -o "$WAN_IFACE" -j MASQUERADE 2>/dev/null \
            || iptables -t nat -A POSTROUTING -s 10.101.0.0/16 -o "$WAN_IFACE" -j MASQUERADE

        # Allow inbound on our ports
        for port in "$API_LISTEN_PORT" "$GATEWAY_LISTEN_PORT" "$RELAY_LISTEN_PORT" 8080; do
            iptables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null \
                || iptables -A INPUT -p tcp --dport "$port" -j ACCEPT
        done

        # Save rules
        if command -v iptables-save >/dev/null; then
            mkdir -p /etc/iptables
            iptables-save > /etc/iptables/rules.v4
            # Restore on boot
            if [ "$PKG_MGR" = "apt" ]; then
                apt-get install -y -qq iptables-persistent 2>/dev/null || true
            fi
        fi
        log "iptables rules applied"
    }

    # Try ufw first (Ubuntu default)
    if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
        for port in "$API_LISTEN_PORT" "$GATEWAY_LISTEN_PORT" "$RELAY_LISTEN_PORT" 8080; do
            ufw allow "$port/tcp" >/dev/null
        done
        log "ufw rules added"
    # Try firewalld (CentOS/RHEL)
    elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
        for port in "$API_LISTEN_PORT" "$GATEWAY_LISTEN_PORT" "$RELAY_LISTEN_PORT" 8080; do
            firewall-cmd --permanent --add-port="$port/tcp" >/dev/null
        done
        firewall-cmd --reload >/dev/null
        log "firewalld rules added"
    else
        configure_firewall_iptables
    fi
fi

# Enable IP forwarding permanently
echo 1 > /proc/sys/net/ipv4/ip_forward
if ! grep -q "net.ipv4.ip_forward" /etc/sysctl.d/99-vpn.conf 2>/dev/null; then
    echo "net.ipv4.ip_forward = 1" > /etc/sysctl.d/99-vpn.conf
    sysctl -p /etc/sysctl.d/99-vpn.conf >/dev/null
fi
log "IP forwarding enabled"

##############################################################################
# START SERVICES
##############################################################################
step "Starting services"

systemctl start vpn-gateway
sleep 1
systemctl start vpn-relay
sleep 1
systemctl start vpn-api

# Verify they started
for svc in vpn-gateway vpn-api; do
    if systemctl is-active --quiet "$svc"; then
        log "$svc: running"
    else
        warn "$svc: failed to start — check: journalctl -u $svc -n 50"
    fi
done

##############################################################################
# CREATE FIRST ACTIVATION KEY
##############################################################################
step "Creating first activation key"

# Wait a moment for API to be ready
sleep 2
FIRST_KEY=""
for i in 1 2 3 4 5; do
    FIRST_KEY=$(curl -s -X POST "http://127.0.0.1:${API_LISTEN_PORT}/admin/keys" \
        -H "X-Admin-Key: $ADMIN_KEY" \
        -H "Content-Type: application/json" \
        -d '{"expires_in":"8760h"}' \
        2>/dev/null | grep -o '"password":"[^"]*"' | cut -d'"' -f4)
    [ -n "$FIRST_KEY" ] && break
    sleep 2
done

##############################################################################
# PRINT SUMMARY
##############################################################################
step "Installation complete"

cat << SUMMARY

${BOLD}╔══════════════════════════════════════════════════════════════╗
║              VPN Server — Installation Summary               ║
╚══════════════════════════════════════════════════════════════╝${NC}

${BOLD}Server:${NC}
  IP address:        ${SERVER_IP}
  WAN interface:     ${WAN_IFACE}

${BOLD}Services:${NC}
  API server:        ${SERVER_IP}:${API_LISTEN_PORT}   (HTTPS управление ключами)
  VPN gateway:       ${SERVER_IP}:${GATEWAY_LISTEN_PORT} (основной туннель)
  VPN relay:         ${SERVER_IP}:${RELAY_LISTEN_PORT} (резервный туннель)
  File server:       ${SERVER_IP}:8080/bin/        (раздача vpn-core клиентам)

${BOLD}Admin key:${NC}
  ${ADMIN_KEY}
  Сохранён в: ${CONFIG_FILE}

${BOLD}Первый ключ активации для клиента:${NC}
  ${FIRST_KEY:-"(не удалось создать автоматически — создайте вручную)"}

${BOLD}Создать ещё ключи:${NC}
  curl -X POST http://127.0.0.1:${API_LISTEN_PORT}/admin/keys \\
    -H "X-Admin-Key: ${ADMIN_KEY}" \\
    -H "Content-Type: application/json" \\
    -d '{"expires_in":"8760h"}'

${BOLD}Установка на Keenetic:${NC}
  API_BASE="https://${SERVER_IP}:${API_LISTEN_PORT}" \\
  BIN_BASE="http://${SERVER_IP}:8080/bin" \\
  sh <(curl -fsSL https://raw.githubusercontent.com/${GITHUB_REPO}/${GITHUB_BRANCH}/keenetic/install.sh)

${BOLD}Управление сервисами:${NC}
  systemctl {start|stop|restart|status} vpn-api
  systemctl {start|stop|restart|status} vpn-gateway
  systemctl {start|stop|restart|status} vpn-relay

${BOLD}Логи:${NC}
  tail -f ${LOG_DIR}/api.log
  tail -f ${LOG_DIR}/gateway.log
  journalctl -u vpn-api -f
  journalctl -u vpn-gateway -f

SUMMARY

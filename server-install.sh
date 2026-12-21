#!/bin/sh
# server-install.sh — установка VPN сервера на VPS через Docker Compose
#
# Использование (одной командой с GitHub):
#   curl -fsSL https://raw.githubusercontent.com/4539617/keenetic-vpn/master/server-install.sh | sh
#
#   Или с параметрами:
#   curl -fsSL https://raw.githubusercontent.com/4539617/keenetic-vpn/master/server-install.sh | \
#     sh -s -- --api-port 8443 --gateway-port 56000
#
# Поддерживаемые ОС: Ubuntu 20.04/22.04/24.04, Debian 11/12, CentOS/RHEL 8/9
# Поддерживаемые архитектуры: amd64, arm64

set -e

##############################################################################
# DEFAULTS
##############################################################################
GITHUB_REPO="4539617/keenetic-vpn"
GITHUB_BRANCH="master"
INSTALL_DIR="/opt/vpn-server"

API_PORT=8443
GATEWAY_PORT=56000
RELAY_PORT=56004
FILES_PORT=8080
ADMIN_KEY=""

##############################################################################
# COLORS
##############################################################################
if [ -t 1 ]; then
    # Реальный ESC-байт: иначе heredoc выводит "\033" буквально
    ESC=$(printf '\033')
    RED="${ESC}[0;31m"; GREEN="${ESC}[0;32m"; YELLOW="${ESC}[1;33m"
    BLUE="${ESC}[0;34m"; BOLD="${ESC}[1m"; NC="${ESC}[0m"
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
        --api-port)      API_PORT="$2";      shift 2 ;;
        --gateway-port)  GATEWAY_PORT="$2";  shift 2 ;;
        --relay-port)    RELAY_PORT="$2";    shift 2 ;;
        --files-port)    FILES_PORT="$2";    shift 2 ;;
        --admin-key)     ADMIN_KEY="$2";     shift 2 ;;
        --install-dir)   INSTALL_DIR="$2";   shift 2 ;;
        --repo)          GITHUB_REPO="$2";   shift 2 ;;
        --branch)        GITHUB_BRANCH="$2"; shift 2 ;;
        -h|--help)
            echo "Usage: $0 [options]"
            echo "  --api-port PORT      API server port          (default: 8443)"
            echo "  --gateway-port PORT  VPN gateway port         (default: 56000)"
            echo "  --relay-port PORT    VPN relay port           (default: 56004)"
            echo "  --files-port PORT    Binary file server port  (default: 8080)"
            echo "  --admin-key KEY      Admin API key (auto-generated if omitted)"
            echo "  --install-dir DIR    Installation directory   (default: /opt/vpn-server)"
            exit 0
            ;;
        *) die "Unknown option: $1" ;;
    esac
done

##############################################################################
# PRE-FLIGHT
##############################################################################
step "Pre-flight checks"

[ "$(id -u)" -eq 0 ] || die "Must be run as root"

# Detect OS
if [ -f /etc/os-release ]; then
    . /etc/os-release
    OS_ID="$ID"
else
    die "Cannot detect OS"
fi

# Detect public IP
SERVER_IP=$(curl -fsSL --max-time 5 https://api.ipify.org 2>/dev/null \
    || curl -fsSL --max-time 5 https://ifconfig.me 2>/dev/null \
    || ip route get 1.1.1.1 | awk '/src/{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -1)
[ -n "$SERVER_IP" ] || die "Cannot detect server public IP"
log "Server IP: $SERVER_IP"

# Generate admin key if not provided
if [ -z "$ADMIN_KEY" ]; then
    ADMIN_KEY=$(cat /proc/sys/kernel/random/uuid | tr -d '-' | head -c 32 \
        2>/dev/null || head -c 16 /dev/urandom | od -A n -t x1 | tr -d ' \n')
fi

##############################################################################
# INSTALL DOCKER
##############################################################################
step "Installing Docker"

install_docker() {
    if command -v docker >/dev/null 2>&1; then
        log "Docker already installed: $(docker --version)"
        return
    fi

    info "Installing Docker..."
    case "$OS_ID" in
        ubuntu|debian)
            apt-get update -qq
            apt-get install -y -qq ca-certificates curl gnupg
            install -m 0755 -d /etc/apt/keyrings
            curl -fsSL https://download.docker.com/linux/${OS_ID}/gpg \
                | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
            chmod a+r /etc/apt/keyrings/docker.gpg
            echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
https://download.docker.com/linux/${OS_ID} $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
                > /etc/apt/sources.list.d/docker.list
            apt-get update -qq
            apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-compose-plugin
            ;;
        centos|rhel|rocky|almalinux|fedora)
            yum install -y -q yum-utils
            yum-config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
            yum install -y -q docker-ce docker-ce-cli containerd.io docker-compose-plugin
            ;;
        *)
            # Universal installer
            curl -fsSL https://get.docker.com | sh
            ;;
    esac

    systemctl enable --now docker
    log "Docker installed: $(docker --version)"
}

install_docker

# Check /dev/net/tun (required for VPN gateway)
if [ ! -c /dev/net/tun ]; then
    mkdir -p /dev/net
    mknod /dev/net/tun c 10 200
    chmod 600 /dev/net/tun
    log "Created /dev/net/tun"
fi
[ -c /dev/net/tun ] || die "/dev/net/tun not available — VPN gateway cannot run"
log "/dev/net/tun: OK"

# Enable IP forwarding on host (needed for TUN NAT inside container)
echo 1 > /proc/sys/net/ipv4/ip_forward
grep -q "net.ipv4.ip_forward" /etc/sysctl.d/99-vpn.conf 2>/dev/null \
    || echo "net.ipv4.ip_forward = 1" > /etc/sysctl.d/99-vpn.conf

##############################################################################
# CLONE / UPDATE REPO
##############################################################################
step "Fetching project files"

if [ -d "$INSTALL_DIR/.git" ]; then
    info "Updating existing installation..."
    git -C "$INSTALL_DIR" pull -q
else
    info "Cloning https://github.com/$GITHUB_REPO ..."
    git clone -q --depth=1 --branch "$GITHUB_BRANCH" \
        "https://github.com/$GITHUB_REPO" "$INSTALL_DIR"
fi
log "Project at: $INSTALL_DIR"

##############################################################################
# WRITE .env
##############################################################################
step "Writing configuration"

# Репо клонируется напрямую в INSTALL_DIR, docker-compose.yml лежит в корне
ENV_FILE="$INSTALL_DIR/.env"

# Don't overwrite existing .env (preserve user changes)
if [ -f "$ENV_FILE" ]; then
    info ".env already exists — keeping it (delete to regenerate)"
    sed -i "s|^SERVER_PUBLIC_IP=.*|SERVER_PUBLIC_IP=${SERVER_IP}|" "$ENV_FILE"
else
    cat > "$ENV_FILE" << ENV_EOF
# VPN Server configuration — auto-generated by server-install.sh
SERVER_PUBLIC_IP=${SERVER_IP}
ADMIN_KEY=${ADMIN_KEY}
API_PORT=${API_PORT}
GATEWAY_PORT=${GATEWAY_PORT}
RELAY_PORT=${RELAY_PORT}
FILES_PORT=${FILES_PORT}
ENV_EOF
    chmod 600 "$ENV_FILE"
    log ".env written: $ENV_FILE"
fi

##############################################################################
# BUILD & START
##############################################################################
step "Building and starting containers"

cd "$INSTALL_DIR"

# Build images
info "Building Docker images (this may take 3-5 minutes on first run)..."
docker compose build

# Start stack
docker compose up -d

# Wait for health
info "Waiting for services to start..."
sleep 5

for svc in vpn-api vpn-gateway; do
    status=$(docker compose ps --format json "$svc" 2>/dev/null \
        | grep -o '"Health":"[^"]*"' | cut -d'"' -f4 || echo "unknown")
    running=$(docker compose ps "$svc" 2>/dev/null | grep -c "Up" || echo "0")
    if [ "$running" -gt 0 ]; then
        log "$svc: running ✓"
    else
        warn "$svc: check logs with: docker compose logs $svc"
    fi
done

##############################################################################
# CREATE FIRST ACTIVATION KEY
##############################################################################
step "Creating first activation key"

FIRST_KEY=""
for i in 1 2 3 4 5; do
    FIRST_KEY=$(curl -s --max-time 5 -X POST \
        "http://127.0.0.1:${API_PORT}/admin/keys" \
        -H "X-Admin-Key: ${ADMIN_KEY}" \
        -H "Content-Type: application/json" \
        -d '{"expires_in":"8760h"}' 2>/dev/null \
        | grep -o '"password":"[^"]*"' | cut -d'"' -f4)
    [ -n "$FIRST_KEY" ] && break
    sleep 3
done

##############################################################################
# PRINT SUMMARY
##############################################################################
step "Done"

cat << SUMMARY

${BOLD}╔══════════════════════════════════════════════════════════════╗
║              VPN Server — Installation Complete              ║
╚══════════════════════════════════════════════════════════════╝${NC}

${BOLD}Сервер:${NC}       ${SERVER_IP}
${BOLD}Каталог:${NC}      ${INSTALL_DIR}/

${BOLD}Контейнеры:${NC}
  vpn-api      → ${SERVER_IP}:${API_PORT}     (API управления ключами)
  vpn-gateway  → ${SERVER_IP}:${GATEWAY_PORT}   (основной VPN туннель)
  vpn-relay    → ${SERVER_IP}:${RELAY_PORT}   (резервный VPN туннель)
  vpn-files    → ${SERVER_IP}:${FILES_PORT}    (раздача vpn-core бинарей)

${BOLD}Admin key:${NC}    ${ADMIN_KEY}

${BOLD}Первый ключ активации:${NC}
  ${FIRST_KEY:-"(создайте вручную командой ниже)"}

${BOLD}Создать ещё ключ:${NC}
  curl -X POST http://127.0.0.1:${API_PORT}/admin/keys \\
    -H "X-Admin-Key: ${ADMIN_KEY}" \\
    -H "Content-Type: application/json" \\
    -d '{"expires_in":"8760h"}'

${BOLD}Установка на Keenetic роутер (выполнять в SSH Entware):${NC}
  curl -fsSL https://raw.githubusercontent.com/${GITHUB_REPO}/${GITHUB_BRANCH}/install.sh -o /tmp/vpn-install.sh && \\
  API_BASE="http://${SERVER_IP}:${API_PORT}" \\
  BIN_BASE="http://${SERVER_IP}:${FILES_PORT}/bin" \\
  VPN_SERVER_PEER="${SERVER_IP}:${GATEWAY_PORT}" \\
  VPN_SERVER_RELAY="${SERVER_IP}:${RELAY_PORT}" \\
  ACTIVATION_KEY="${FIRST_KEY:-ВСТАВЬ_КЛЮЧ}" \\
  sh /tmp/vpn-install.sh

${BOLD}Управление:${NC}
  cd ${INSTALL_DIR}
  docker compose ps                  # статус
  docker compose logs -f vpn-gateway # логи шлюза
  docker compose restart vpn-api     # перезапуск
  docker compose pull && docker compose up -d --build  # обновление

SUMMARY

#!/bin/sh
# VPN installer for Keenetic (Entware)
# Requires: Entware, opkg, iptables, ip, wget/curl
# Tested on: KeeneticOS 4.x, MIPS/ARM/ARM64
#
# Usage — одной командой, скрипт берётся С ВАШЕГО VPS (адреса уже подставлены):
#   wget -qO- http://YOUR_VPS:8080/install.sh | ACTIVATION_KEY=abc123 sh
#   (без ACTIVATION_KEY ключ будет запрошен с терминала)
#
# Копия из GitHub содержит заглушки @SERVER_IP@ и работает только с явными ENV:
#   API_BASE=http://YOUR_VPS:8443 BIN_BASE=http://YOUR_VPS:8080/bin \
#   VPN_SERVER_PEER=YOUR_VPS:56000 VPN_SERVER_RELAY=YOUR_VPS:56004 \
#   ACTIVATION_KEY=abc123 sh install.sh

set -e

##############################################################################
# CONFIGURATION — берётся из ENV, с fallback на defaults
##############################################################################
# Токены @...@ подставляет vpn-files при раздаче /install.sh (см. server/files-gen-install.sh)
VPN_SERVER_PEER="${VPN_SERVER_PEER:-@SERVER_IP@:@GATEWAY_PORT@}"   # Gateway server IP:port
VPN_SERVER_RELAY="${VPN_SERVER_RELAY:-@SERVER_IP@:@RELAY_PORT@}"   # Relay/fallback IP:port
API_BASE="${API_BASE:-http://@SERVER_IP@:@API_PORT@}"              # Your API server base URL
BIN_BASE="${BIN_BASE:-http://@SERVER_IP@:@FILES_PORT@/bin}"        # Binary download base URL

# Entware-утилиты (ip-full, iptables) лежат в /opt/sbin и /opt/bin
export PATH="/opt/sbin:/opt/bin:/opt/usr/bin:$PATH"
PANEL_PORT="${PANEL_PORT:-18443}"                          # Web panel TCP port (LAN-side)

# State directory on Keenetic persistent storage
STATE_DIR="/opt/etc/vpn-state"
# Where the VPN binary will be installed
BIN_DIR="/opt/usr/bin"
# TUN interface name
TUN_IFACE="vpntun0"
# Routing table ID for policy routing
RT_TABLE=197
# Mark used for mangle/policy routing
FW_MARK=0xC1
FW_MASK=0xFF

##############################################################################
# HELPERS
##############################################################################
die() { echo "[ERROR] $*" >&2; exit 1; }
log() { echo "[INFO]  $*"; }
warn() { echo "[WARN]  $*" >&2; }

require_root() {
    [ "$(id -u)" -eq 0 ] || die "Must be run as root"
}

require_cmd() {
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
    done
}

# elf_endian — порядок байт по ELF-заголовку системного бинаря (EI_DATA, 5-й байт:
# 1 = little-endian, 2 = big-endian). uname -m на Keenetic печатает "mips" и для
# little-endian, а `od -t` в BusyBox отсутствует, поэтому читаем байт через dd+tr.
elf_endian() {
    local probe b
    for probe in /bin/busybox /bin/sh /bin/ls /opt/bin/busybox; do
        [ -f "$probe" ] || continue
        b=$(dd if="$probe" bs=1 skip=5 count=1 2>/dev/null | tr '\001\002' '12')
        case "$b" in
            1) echo little; return 0 ;;
            2) echo big; return 0 ;;
        esac
    done
    echo unknown
}

detect_arch() {
    local arch endian
    arch=$(uname -m)
    if [ -n "${ARCH_OVERRIDE:-}" ]; then
        echo "$ARCH_OVERRIDE"
        return 0
    fi
    case "$arch" in
        aarch64|arm64)   echo "arm64" ;;
        armv7*)          echo "arm" ;;
        mips)
            # Keenetic MIPS: порядок байт решает ELF-заголовок, а не uname
            endian=$(elf_endian)
            case "$endian" in
                little) echo "mipsle" ;;
                big)    echo "mips" ;;
                *)      die "Cannot detect MIPS endianness. Set ARCH_OVERRIDE=mipsle (or mips) and re-run" ;;
            esac
            ;;
        mipsel|mips64el) echo "mipsle" ;;
        x86_64)          echo "amd64" ;;
        *)               die "Unsupported architecture: $arch" ;;
    esac
}

# Deterministic device ID: SHA256("meridian-device-v1:<iface_mac>") first 32 hex chars
get_device_id() {
    local iface="$1"
    # Try br0 (LAN bridge) first, then eth0
    for iface in br0 eth0 eth1; do
        local mac=""
        mac=$(cat "/sys/class/net/$iface/address" 2>/dev/null | tr -d ':' | tr '[:upper:]' '[:lower:]')
        [ -n "$mac" ] && break
    done
    [ -z "$mac" ] && die "Cannot determine MAC address for device ID"
    local input="meridian-device-v1:$mac"
    echo -n "$input" | sha256sum | cut -c1-32
}

# Generate random 32-char hex string
rand_hex() {
    head -c 16 /dev/urandom | hexdump -ve '"%02x"' 2>/dev/null \
        || cat /proc/sys/kernel/random/uuid | tr -d '-' | head -c 32
}

##############################################################################
# NETWORK HELPERS
##############################################################################

# Find LAN interface (bridge with DHCP server)
detect_lan_iface() {
    # On Keenetic, br0 is the LAN bridge
    for iface in br0 LAN; do
        ip link show "$iface" >/dev/null 2>&1 && echo "$iface" && return
    done
    die "Cannot detect LAN bridge interface"
}

# Find WAN interface (default route iface)
detect_wan_iface() {
    ip route show default | awk '/^default/ { print $5 }' | head -1
}

# Get LAN IPv4 address (router IP)
get_lan_ip() {
    local iface="$1"
    ip addr show "$iface" | awk '/inet / { split($2, a, "/"); print a[1] }' | head -1
}

# Get LAN CIDR (e.g. 192.168.1.0/24) — чистый awk, без python3/ipcalc
get_lan_cidr() {
    local iface="$1"
    ip addr show "$iface" | awk '/inet / {
        split($2, a, "/"); split(a[1], o, "."); p = a[2] + 0
        ip = ((o[1] * 256 + o[2]) * 256 + o[3]) * 256 + o[4]
        bs = 2 ^ (32 - p); n = int(ip / bs) * bs
        printf "%d.%d.%d.%d/%d\n", int(n / 16777216) % 256, int(n / 65536) % 256, int(n / 256) % 256, n % 256, p
        exit
    }'
}

# Find a free /30 in 198.18.0.0/15 for container link
find_free_slash30() {
    for n in 0 4 8 12 16 20 24 28 32 36 40 44; do
        local gw="198.18.0.$((n+1))"
        local be="198.18.0.$((n+2))"
        # Check if any address in this /30 is already used
        if ! ip route show | grep -q "198.18.0.$n\|198.18.0.$((n+1))\|198.18.0.$((n+2))\|198.18.0.$((n+3))"; then
            if ! ip addr show | grep -q "198.18.0.$n\|198.18.0.$((n+1))\|198.18.0.$((n+2))\|198.18.0.$((n+3))"; then
                echo "$gw $be"
                return 0
            fi
        fi
    done
    die "No free /30 available in 198.18.0.0/15"
}

##############################################################################
# IPTABLES FIREWALL SETUP
##############################################################################

# Comment prefix for all our rules (allows cleanup by grep on comment)
# Note: standard iptables doesn't support --comment easily; we use iptables
# with -m comment --comment "..." where available, otherwise chains suffice.

FW_OWNER=""   # filled in after TAG is set

ipt() { iptables "$@"; }
ipt6() { ip6tables "$@" 2>/dev/null || true; }

# Create named chain if not exists
ipt_chain_ensure() {
    local table="$1" chain="$2"
    iptables -t "$table" -N "$chain" 2>/dev/null || true
}

# Add rule with our comment tag
ipt_add() {
    local table="$1"; shift
    local chain="$1"; shift
    iptables -t "$table" -A "$chain" "$@" -m comment --comment "$FW_OWNER" 2>/dev/null \
        || iptables -t "$table" -A "$chain" "$@"
}

# Flush all rules we own (by comment)
fw_cleanup() {
    local owner="$1"
    log "Removing firewall rules for owner: $owner"

    for table in filter nat mangle raw; do
        for chain in INPUT OUTPUT FORWARD PREROUTING POSTROUTING; do
            # List rules with line numbers, find our comment, delete in reverse
            iptables -t "$table" -S "$chain" 2>/dev/null | grep -- "--comment $owner" | \
            while read -r rule; do
                local linenum
                linenum=$(iptables -t "$table" --line-numbers -L "$chain" 2>/dev/null | \
                    grep "$owner" | awk '{print $1}' | sort -rn | head -1)
                [ -n "$linenum" ] && iptables -t "$table" -D "$chain" "$linenum" 2>/dev/null || true
            done
        done
    done

    # Also flush our custom chains
    for table in filter mangle; do
        for chain in "vpn-black-$TAG" "vpn-white-$TAG" "vpn-guard-$TAG"; do
            iptables -t "$table" -F "$chain" 2>/dev/null || true
            iptables -t "$table" -X "$chain" 2>/dev/null || true
        done
    done

    # Remove routing table entries
    ip route flush table "$RT_TABLE" 2>/dev/null || true
    ip rule del fwmark "$FW_MARK/$FW_MASK" table "$RT_TABLE" 2>/dev/null || true

    # Remove TUN interface if present
    ip link del "$TUN_IFACE" 2>/dev/null || true
}

# Install drop-by-default quarantine (fail-closed for LAN traffic while VPN starts)
fw_quarantine_install() {
    local lan_cidr="$1"
    local wan_iface="$2"
    log "Installing quarantine firewall (drop LAN outbound)"

    # Drop all LAN→WAN forwarding until VPN is up
    ipt_add raw PREROUTING -s "$lan_cidr" -j DROP
    ipt_add raw PREROUTING -d "$lan_cidr" -j DROP
    log "Quarantine active: LAN traffic dropped"
}

fw_quarantine_remove() {
    local lan_cidr="$1"
    log "Removing quarantine"
    iptables -t raw -D PREROUTING -s "$lan_cidr" -j DROP 2>/dev/null || true
    iptables -t raw -D PREROUTING -d "$lan_cidr" -j DROP 2>/dev/null || true
}

# Setup policy routing: LAN traffic matching address-list → routing-mark → rt table → VPN
fw_policy_install() {
    local lan_iface="$1"
    local lan_cidr="$2"
    local wan_iface="$3"
    local tun_iface="$4"

    log "Setting up policy routing (table $RT_TABLE, mark $FW_MARK)"

    # Routing table: default via TUN, blackhole fallback
    ip route add blackhole default metric 254 table "$RT_TABLE" 2>/dev/null || true

    # Wait for TUN to have IP
    local tun_ip=""
    local i=0
    while [ $i -lt 90 ]; do
        tun_ip=$(ip addr show "$tun_iface" 2>/dev/null | awk '/inet / { split($2,a,"/"); print a[1] }' | head -1)
        [ -n "$tun_ip" ] && break
        sleep 1; i=$((i+1))
    done
    [ -z "$tun_ip" ] && die "TUN interface $tun_iface did not get IP in 90s"
    log "TUN up: $tun_iface -> $tun_ip"

    # Add VPN gateway route
    ip route add default via "$tun_ip" dev "$tun_iface" metric 1 table "$RT_TABLE" 2>/dev/null || true

    # Policy rule: marked packets use our table
    ip rule add fwmark "$FW_MARK/$FW_MASK" table "$RT_TABLE" priority 100 2>/dev/null || true

    # Mangle: mark packets destined for VPN address-list
    # Black mode: specific destinations → VPN
    ipt_chain_ensure mangle "vpn-black-$TAG"
    ipt_add mangle PREROUTING -i "$lan_iface" -s "$lan_cidr" -j "vpn-black-$TAG"

    # White mode: all LAN traffic → VPN except exclusions
    ipt_chain_ensure mangle "vpn-white-$TAG"
    # (activated when mode=white is requested)

    # Allow VPN-routed traffic through FORWARD
    ipt_add filter FORWARD -i "$lan_iface" -o "$tun_iface" -s "$lan_cidr" \
        -m mark --mark "$FW_MARK/$FW_MASK" -j ACCEPT
    ipt_add filter FORWARD -i "$tun_iface" -o "$lan_iface" -d "$lan_cidr" \
        -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

    # NAT for VPN traffic (masquerade via TUN)
    ipt_add nat POSTROUTING -o "$tun_iface" -s "$lan_cidr" -j MASQUERADE

    # Allow router itself to access panel
    ipt_add filter INPUT -i "$lan_iface" -s "$lan_cidr" -d "$(get_lan_ip "$lan_iface")" \
        -p tcp --dport "$PANEL_PORT" -j ACCEPT

    log "Policy routing installed"
}

# Apply black/white mode: add/remove destination marks
fw_set_mode() {
    local mode="$1"         # "black", "white", or "off"
    local addr_list="$2"    # file with one IP prefix per line
    local lan_iface="$3"
    local lan_cidr="$4"
    local tun_iface="$5"

    # Clear existing mode rules from our custom chains
    iptables -t mangle -F "vpn-black-$TAG" 2>/dev/null || true
    iptables -t mangle -F "vpn-white-$TAG" 2>/dev/null || true

    case "$mode" in
        off)
            log "VPN mode: OFF (no traffic routed via VPN)"
            ;;
        black)
            log "VPN mode: BLACK (listed destinations → VPN)"
            # For each prefix in addr_list: mark it
            if [ -f "$addr_list" ]; then
                while IFS= read -r prefix; do
                    [ -z "$prefix" ] && continue
                    iptables -t mangle -A "vpn-black-$TAG" \
                        -d "$prefix" \
                        -j MARK --set-mark "$FW_MARK/$FW_MASK" 2>/dev/null || true
                done < "$addr_list"
            fi
            ;;
        white)
            log "VPN mode: WHITE (all traffic → VPN except exclusions)"
            # Exclude LAN-local destinations
            iptables -t mangle -A "vpn-white-$TAG" \
                -d "$lan_cidr" -j ACCEPT 2>/dev/null || true
            # Exclude router IP
            iptables -t mangle -A "vpn-white-$TAG" \
                -d "$(get_lan_ip "$lan_iface")" -j ACCEPT 2>/dev/null || true
            # Exclusion list (if provided)
            if [ -f "${addr_list}.exclude" ]; then
                while IFS= read -r prefix; do
                    [ -z "$prefix" ] && continue
                    iptables -t mangle -A "vpn-white-$TAG" \
                        -d "$prefix" -j ACCEPT 2>/dev/null || true
                done < "${addr_list}.exclude"
            fi
            # Mark everything else
            iptables -t mangle -A "vpn-white-$TAG" \
                -j MARK --set-mark "$FW_MARK/$FW_MASK" 2>/dev/null || true
            # Switch prerouting to white chain
            iptables -t mangle -D PREROUTING \
                -i "$lan_iface" -s "$lan_cidr" -j "vpn-black-$TAG" 2>/dev/null || true
            iptables -t mangle -A PREROUTING \
                -i "$lan_iface" -s "$lan_cidr" -j "vpn-white-$TAG" 2>/dev/null || true
            ;;
        *)
            die "Unknown mode: $mode"
            ;;
    esac
}

##############################################################################
# API CLIENT
##############################################################################

# POST to API, return JSON response
api_post() {
    local endpoint="$1"
    local body="$2"
    wget -q -O- \
        --header="Content-Type: application/json" \
        --post-data="$body" \
        "$API_BASE$endpoint" 2>/dev/null \
    || curl -s -X POST \
        -H "Content-Type: application/json" \
        -d "$body" \
        "$API_BASE$endpoint"
}

# GET API endpoint
api_get() {
    local endpoint="$1"
    wget -q -O- "$API_BASE$endpoint" 2>/dev/null \
        || curl -s "$API_BASE$endpoint"
}

# Check API health
check_api_health() {
    local resp
    resp=$(api_get "/v1/health") || die "API server unreachable"
    echo "$resp" | grep -q '"status":"ok"' || die "API health check failed: $resp"
    log "API server: OK"
}

# Register device and get key
# Returns key on stdout
authorize_key() {
    local password="$1"
    local device_id="$2"
    local hw_id="$3"
    local body="{\"password\":\"$password\",\"device_id\":\"$device_id\",\"hw_id\":\"$hw_id\"}"
    local resp
    resp=$(api_post "/v1/key" "$body") || die "Key API request failed"
    # Parse "key" field (simple grep, no jq required)
    local key
    key=$(echo "$resp" | grep -o '"key":"[^"]*"' | cut -d'"' -f4)
    [ -z "$key" ] && die "Key authorization failed: $resp"
    echo "$key"
}

# Get relay/transport links (peer addresses + tokens)
get_relay_links() {
    local key="$1"
    local device_id="$2"
    local body="{\"key\":\"$key\",\"device_id\":\"$device_id\"}"
    local resp
    resp=$(api_post "/v1/relay-links" "$body") || die "Relay links API failed"
    echo "$resp"
}

##############################################################################
# BINARY MANAGEMENT
##############################################################################

download_binary() {
    local name="$1"
    local arch="$2"
    local dest="$BIN_DIR/$name"
    # Сервер отдаёт плоский каталог: <BIN_BASE>/vpn-core-<arch> и <BIN_BASE>/SHA256SUMS
    local remote="$name-$arch"
    local url="$BIN_BASE/$remote"

    log "Downloading $name ($arch)..."
    mkdir -p "$BIN_DIR"

    wget -q -O "$dest.tmp" "$url" 2>/dev/null \
        || curl -s -o "$dest.tmp" "$url" \
        || die "Failed to download $name from $url"

    # Verify checksum if SHA256SUMS available
    local sumfile="$BIN_DIR/SHA256SUMS"
    if wget -q -O "$sumfile.tmp" "$BIN_BASE/SHA256SUMS" 2>/dev/null \
        || curl -sf -o "$sumfile.tmp" "$BIN_BASE/SHA256SUMS" 2>/dev/null; then
        local expected
        expected=$(grep "^[0-9a-f]*  *$remote\$" "$sumfile.tmp" | awk '{print $1}')
        if [ -n "$expected" ]; then
            local actual
            actual=$(sha256sum "$dest.tmp" | awk '{print $1}')
            [ "$actual" = "$expected" ] || die "Checksum mismatch for $name: got $actual, want $expected"
            log "$name checksum OK"
        fi
        mv "$sumfile.tmp" "$sumfile"
    fi

    chmod 755 "$dest.tmp"
    # Бинарь не той архитектуры падает только при запуске ("Exec format error" / shell
    # пытается исполнить ELF как скрипт). vpn-core без аргументов обязан дойти до
    # собственной проверки флагов и напечатать "-peer is required"; vpn-panel -check
    # печатает "vpn-panel ok".
    local probe_out expect=""
    case "$name" in
        vpn-core)  probe_out=$("$dest.tmp" 2>&1 </dev/null) || true; expect="-peer is required" ;;
        vpn-panel) probe_out=$("$dest.tmp" -check 2>&1 </dev/null) || true; expect="vpn-panel ok" ;;
    esac
    if [ -n "$expect" ]; then
        case "$probe_out" in
            *"$expect"*) ;;
            *) rm -f "$dest.tmp"
               die "$name ($arch) не запускается на этом устройстве — неверная архитектура. Запустите с ARCH_OVERRIDE=<mipsle|mips|arm|arm64|amd64>" ;;
        esac
    fi

    mv "$dest.tmp" "$dest"
    log "$name installed to $dest"
}

##############################################################################
# VPN PROCESS MANAGEMENT
##############################################################################

PID_FILE="/var/run/vpn-core.pid"
LOG_FILE="/var/log/vpn-core.log"

vpn_start() {
    local peer="$1"
    local device_id="$2"
    local password_file="$3"

    log "Starting vpn-core: peer=$peer device_id=$device_id"
    "$BIN_DIR/vpn-core" \
        -mode raw \
        -tun "$TUN_IFACE" \
        -peer "$peer" \
        -device-id "$device_id" \
        -password-file "$password_file" \
        >> "$LOG_FILE" 2>&1 &
    echo $! > "$PID_FILE"
    log "vpn-core PID=$(cat $PID_FILE)"
}

vpn_stop() {
    if [ -f "$PID_FILE" ]; then
        local pid
        pid=$(cat "$PID_FILE")
        kill "$pid" 2>/dev/null || true
        rm -f "$PID_FILE"
        log "vpn-core stopped"
    fi
}

vpn_alive() {
    [ -f "$PID_FILE" ] && kill -0 "$(cat $PID_FILE)" 2>/dev/null
}

# Wait for TUN interface to get an IP
wait_for_tun() {
    local tun="$1"
    local timeout="${2:-90}"
    local i=0
    log "Waiting for $tun to get IP (timeout ${timeout}s)..."
    while [ $i -lt "$timeout" ]; do
        local ip
        ip=$(ip addr show "$tun" 2>/dev/null | awk '/inet / { split($2,a,"/"); print a[1] }' | head -1)
        if [ -n "$ip" ]; then
            log "$tun got IP: $ip"
            return 0
        fi
        sleep 1; i=$((i+1))
    done
    return 1
}

##############################################################################
# PANEL / HEALTH SUPERVISOR (Entware service)
##############################################################################

# Веб-панель: отдельный сервис S96vpn-panel. Слушает только LAN-адрес роутера.
write_panel_init() {
    local lan_ip="$1"
    cat > /opt/etc/init.d/S96vpn-panel << PANEL_EOF
#!/bin/sh
DESC="VPN web panel"
PIDF=/var/run/vpn-panel.pid
LISTEN="${lan_ip}:${PANEL_PORT}"

start() {
    if [ -f "\$PIDF" ] && kill -0 "\$(cat \$PIDF)" 2>/dev/null; then
        echo "vpn-panel already running"; return 0
    fi
    "${BIN_DIR}/vpn-panel" -listen "\$LISTEN" >> /var/log/vpn-panel.log 2>&1 &
    echo \$! > "\$PIDF"
    echo "vpn-panel: http://\$LISTEN"
}
stop() {
    [ -f "\$PIDF" ] && kill "\$(cat \$PIDF)" 2>/dev/null
    rm -f "\$PIDF"
}
case "\$1" in
    start)   start ;;
    stop)    stop ;;
    restart) stop; sleep 1; start ;;
    status)
        if [ -f "\$PIDF" ] && kill -0 "\$(cat \$PIDF)" 2>/dev/null; then echo "panel: running"; else echo "panel: stopped"; fi ;;
    *) echo "Usage: \$0 {start|stop|restart|status}"; exit 1 ;;
esac
PANEL_EOF
    chmod 755 /opt/etc/init.d/S96vpn-panel
    log "Panel init script written: /opt/etc/init.d/S96vpn-panel"
}

write_init_script() {
    local svc_file="/opt/etc/init.d/S95vpn"
    cat > "$svc_file" << 'INIT_EOF'
#!/bin/sh

ENABLED=yes
DESC="VPN Tunnel"
STATE_DIR="/opt/etc/vpn-state"

. /opt/etc/vpn-state/vpn.conf

start() {
    echo "Starting VPN..."
    /opt/etc/vpn-state/supervisor.sh start &
    echo "VPN starting in background, PID=$!"
}

stop() {
    echo "Stopping VPN..."
    /opt/etc/vpn-state/supervisor.sh stop
}

restart() {
    stop
    sleep 2
    start
}

case "$1" in
    start)   start ;;
    stop)    stop ;;
    restart) restart ;;
    status)
        if [ -f /var/run/vpn-core.pid ] && kill -0 "$(cat /var/run/vpn-core.pid)" 2>/dev/null; then
            echo "VPN: running (PID=$(cat /var/run/vpn-core.pid))"
        else
            echo "VPN: stopped"
        fi
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|status}"
        exit 1
        ;;
esac
INIT_EOF
    chmod 755 "$svc_file"
    log "Init script written: $svc_file"
}

write_supervisor() {
    local peer="$1"
    local relay="$2"
    local device_id="$3"
    local lan_iface="$4"
    local lan_cidr="$5"
    local wan_iface="$6"

    cat > "$STATE_DIR/supervisor.sh" << SUPER_EOF
#!/bin/sh
# VPN Supervisor — started by init script
# Monitors vpn-core, re-establishes connection on failure

PEER="${peer}"
RELAY="${relay}"
DEVICE_ID="${device_id}"
PASSWORD_FILE="${STATE_DIR}/key"
TUN_IFACE="${TUN_IFACE}"
RT_TABLE="${RT_TABLE}"
FW_MARK="${FW_MARK}"
LAN_IFACE="${lan_iface}"
LAN_CIDR="${lan_cidr}"
WAN_IFACE="${wan_iface}"
BIN_DIR="${BIN_DIR}"
STATE_DIR="${STATE_DIR}"

PID_FILE="/var/run/vpn-core.pid"
SUP_PID_FILE="/var/run/vpn-supervisor.pid"
LOG_FILE="/var/log/vpn-core.log"
READY_FILE="\${STATE_DIR}/tun-ready"

# Останавливает цикл supervisor. Без этого "stop" убивал только vpn-core, а
# supervisor тут же запускал его снова, и после переустановки работало несколько
# supervisor одновременно.
kill_supervisor() {
    if [ -f "\$SUP_PID_FILE" ]; then
        local sp
        sp=\$(cat "\$SUP_PID_FILE" 2>/dev/null)
        [ -n "\$sp" ] && [ "\$sp" != "\$\$" ] && kill "\$sp" 2>/dev/null || true
        rm -f "\$SUP_PID_FILE"
    fi
}

fw_up() {
    # Remove quarantine
    iptables -t raw -D PREROUTING -s "\$LAN_CIDR" -j DROP 2>/dev/null || true
    iptables -t raw -D PREROUTING -d "\$LAN_CIDR" -j DROP 2>/dev/null || true

    # Policy route: marked traffic goes via TUN
    local tun_ip=\$(ip addr show "\$TUN_IFACE" 2>/dev/null | \\
        awk '/inet / { split(\$2,a,"/"); print a[1] }' | head -1)
    [ -z "\$tun_ip" ] && { echo "TUN has no IP, skipping fw_up"; return 1; }

    ip route flush table "\$RT_TABLE" 2>/dev/null || true
    ip route add blackhole default metric 254 table "\$RT_TABLE" 2>/dev/null || true
    ip route add default dev "\$TUN_IFACE" metric 1 table "\$RT_TABLE" 2>/dev/null || true
    ip rule add fwmark "\$FW_MARK" table "\$RT_TABLE" priority 100 2>/dev/null || true

    # Forwarding
    iptables -t filter -C FORWARD -i "\$LAN_IFACE" -o "\$TUN_IFACE" -m mark \\
        --mark "\$FW_MARK" -j ACCEPT 2>/dev/null || \\
    iptables -t filter -I FORWARD -i "\$LAN_IFACE" -o "\$TUN_IFACE" -m mark \\
        --mark "\$FW_MARK" -j ACCEPT

    iptables -t filter -C FORWARD -i "\$TUN_IFACE" -o "\$LAN_IFACE" \\
        -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || \\
    iptables -t filter -I FORWARD -i "\$TUN_IFACE" -o "\$LAN_IFACE" \\
        -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

    iptables -t nat -C POSTROUTING -o "\$TUN_IFACE" -s "\$LAN_CIDR" -j MASQUERADE 2>/dev/null || \\
    iptables -t nat -A POSTROUTING -o "\$TUN_IFACE" -s "\$LAN_CIDR" -j MASQUERADE

    touch "\$READY_FILE"
    echo "VPN routing UP: TUN=\$tun_ip mark=\$FW_MARK table=\$RT_TABLE"
}

fw_down() {
    rm -f "\$READY_FILE"
    ip route flush table "\$RT_TABLE" 2>/dev/null || true
    ip rule del fwmark "\$FW_MARK" table "\$RT_TABLE" 2>/dev/null || true
}

start_core() {
    local peer="\$1"
    echo "Starting vpn-core: peer=\$peer"
    "\$BIN_DIR/vpn-core" \\
        -mode raw \\
        -tun "\$TUN_IFACE" \\
        -peer "\$peer" \\
        -device-id "\$DEVICE_ID" \\
        -password-file "\$PASSWORD_FILE" \\
        >> "\$LOG_FILE" 2>&1 &
    echo \$! > "\$PID_FILE"
}

stop_core() {
    fw_down
    if [ -f "\$PID_FILE" ]; then
        kill "\$(cat \$PID_FILE)" 2>/dev/null || true
        rm -f "\$PID_FILE"
    fi
    ip link del "\$TUN_IFACE" 2>/dev/null || true
}

wait_tun() {
    local i=0
    while [ \$i -lt 90 ]; do
        ip addr show "\$TUN_IFACE" 2>/dev/null | grep -q 'inet ' && return 0
        sleep 1; i=\$((i+1))
    done
    return 1
}

run_supervisor() {
    kill_supervisor
    echo \$\$ > "\$SUP_PID_FILE"
    # Правила iptables живут в RAM и пропадают при перезагрузке, а status-файл на
    # флешке остаётся и говорит "уже применено". Сбрасываем его при старте, чтобы
    # watcher заново применил сохранённый режим.
    rm -f "\$STATE_DIR/policy-host-status.json"
    local consecutive_fail=0
    local current_peer="\$PEER"

    while true; do
        stop_core

        # Карантин на всю LAN здесь НЕ ставим: он рвёт SSH к самому роутеру.
        # Пока VPN не поднят, fw_down убирает метку, и трафик идёт напрямую.
        start_core "\$current_peer"

        if wait_tun; then
            fw_up
            consecutive_fail=0
            echo "VPN connected via \$current_peer"
        else
            echo "TUN timeout, retrying..."
            consecutive_fail=\$((consecutive_fail+1))
            # Switch to relay after 3 consecutive failures
            if [ \$consecutive_fail -ge 3 ]; then
                if [ "\$current_peer" = "\$PEER" ]; then
                    current_peer="\$RELAY"
                    echo "Switching to relay: \$current_peer"
                else
                    current_peer="\$PEER"
                    echo "Switching back to primary: \$current_peer"
                fi
                consecutive_fail=0
            fi
            continue
        fi

        # Monitor loop
        while true; do
            sleep 10
            # Применяем policy-request.json из этого же цикла: crond на Keenetic не
            # читает /opt/etc/cron.d и часто не запущен, а supervisor работает всегда.
            [ -x "\$STATE_DIR/policy-watcher.sh" ] && \\
                "\$STATE_DIR/policy-watcher.sh" >> /var/log/vpn-policy.log 2>&1
            if [ ! -f "\$PID_FILE" ] || ! kill -0 "\$(cat \$PID_FILE)" 2>/dev/null; then
                echo "vpn-core died, restarting..."
                break
            fi
            # Check TUN still has IP
            ip addr show "\$TUN_IFACE" 2>/dev/null | grep -q 'inet ' || {
                echo "TUN lost IP, restarting..."
                break
            }
        done
    done
}

case "\$1" in
    start) run_supervisor ;;
    stop)  kill_supervisor; stop_core ;;
    *)     echo "Usage: \$0 {start|stop}"; exit 1 ;;
esac
SUPER_EOF
    chmod 755 "$STATE_DIR/supervisor.sh"
    log "Supervisor script written"
}

write_policy_watcher() {
    local lan_iface="$1"
    local lan_cidr="$2"

    # Cron-based policy request processor (analogous to native-mode-dispatch.rsc)
    # Checks STATE_DIR/policy-request.json every 30s and applies mode/list changes
    cat > "$STATE_DIR/policy-watcher.sh" << WATCHER_EOF
#!/bin/sh
# Policy watcher — processes policy-request.json from web panel
# Run via crond every 30s

STATE_DIR="${STATE_DIR}"
REQUEST="\${STATE_DIR}/policy-request.json"
STATUS="\${STATE_DIR}/policy-host-status.json"
FW_MARK="${FW_MARK}"
TUN_IFACE="${TUN_IFACE}"
LAN_IFACE="${lan_iface}"
LAN_CIDR="${lan_cidr}"

[ -f "\$REQUEST" ] || exit 0

# Parse mode and request_id (no jq required — simple grep)
MODE=\$(grep -o '"mode":"[^"]*"' "\$REQUEST" | cut -d'"' -f4)
REQ_ID=\$(grep -o '"request_id":"[^"]*"' "\$REQUEST" | cut -d'"' -f4)

# Check if already processed
if [ -f "\$STATUS" ]; then
    LAST=\$(grep -o '"last":"[^"]*"' "\$STATUS" | cut -d'"' -f4)
    [ "\$LAST" = "\$REQ_ID" ] && exit 0
fi

echo "Applying policy mode=\$MODE req=\$REQ_ID"

ADDR_LIST="\${STATE_DIR}/addr-list-\${REQ_ID}.txt"

# Extract prefixes array and write to addr list file
# Берём только IPv4-префиксы вида a.b.c.d[/n] из массива "prefixes" (без python/jq)
sed -n 's/.*"prefixes" *: *\[\([^]]*\)\].*/\1/p' "\$REQUEST" | tr ',' '\n' | tr -d ' "' \\
    | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(/[0-9]+)?\$' > "\$ADDR_LIST" || : > "\$ADDR_LIST"

# Flush existing mangle marks
iptables -t mangle -F vpn-black 2>/dev/null || true
iptables -t mangle -F vpn-white 2>/dev/null || true

case "\$MODE" in
    off)
        iptables -t mangle -D PREROUTING -i "\$LAN_IFACE" -s "\$LAN_CIDR" -j vpn-black 2>/dev/null || true
        iptables -t mangle -D PREROUTING -i "\$LAN_IFACE" -s "\$LAN_CIDR" -j vpn-white 2>/dev/null || true
        ;;
    black)
        iptables -t mangle -F vpn-black 2>/dev/null || iptables -t mangle -N vpn-black
        while IFS= read -r prefix; do
            [ -z "\$prefix" ] && continue
            iptables -t mangle -A vpn-black -d "\$prefix" -j MARK --set-mark "\$FW_MARK" 2>/dev/null || true
        done < "\$ADDR_LIST"
        iptables -t mangle -C PREROUTING -i "\$LAN_IFACE" -s "\$LAN_CIDR" -j vpn-black 2>/dev/null || \\
        iptables -t mangle -A PREROUTING -i "\$LAN_IFACE" -s "\$LAN_CIDR" -j vpn-black
        ;;
    white)
        iptables -t mangle -F vpn-white 2>/dev/null || iptables -t mangle -N vpn-white
        iptables -t mangle -A vpn-white -d "\$LAN_CIDR" -j ACCEPT
        while IFS= read -r prefix; do
            [ -z "\$prefix" ] && continue
            iptables -t mangle -A vpn-white -d "\$prefix" -j ACCEPT 2>/dev/null || true
        done < "\$ADDR_LIST"
        iptables -t mangle -A vpn-white -j MARK --set-mark "\$FW_MARK"
        iptables -t mangle -C PREROUTING -i "\$LAN_IFACE" -s "\$LAN_CIDR" -j vpn-white 2>/dev/null || \\
        iptables -t mangle -A PREROUTING -i "\$LAN_IFACE" -s "\$LAN_CIDR" -j vpn-white
        ;;
esac

# Write status
cat > "\$STATUS" << STATUSEOF
{"schema":1,"request_id":"\$REQ_ID","mode":"\$MODE","status":"applied","last":"\$REQ_ID"}
STATUSEOF

echo "Policy applied: mode=\$MODE req=\$REQ_ID"
WATCHER_EOF
    chmod 755 "$STATE_DIR/policy-watcher.sh"
    log "Policy watcher script written"

    # Раньше watcher регистрировался в /opt/etc/cron.d/vpn, но BusyBox crond этот
    # каталог не читает. Теперь его вызывает supervisor (раз в ~10 с).
    rm -f /opt/etc/cron.d/vpn
}

##############################################################################
# MAIN INSTALL FLOW
##############################################################################

TAG=""           # unique install tag (hex)
MODE_V6=0        # 1 if IPv6 is available

# Ставим недостающее ДО require_cmd. kmod-* в Entware нет — модули ядра идут с прошивкой.
ensure_packages() {
    command -v opkg >/dev/null 2>&1 \
        || die "opkg не найден: Entware не установлен или вы не в его оболочке"
    local pkgs=""
    [ -x /opt/sbin/ip ] || pkgs="$pkgs ip-full"
    command -v iptables >/dev/null 2>&1 || pkgs="$pkgs iptables"
    command -v sha256sum >/dev/null 2>&1 || pkgs="$pkgs coreutils-sha256sum"
    command -v curl >/dev/null 2>&1 || pkgs="$pkgs curl"
    [ -x /opt/sbin/crond ] || [ -x /opt/sbin/cron ] || pkgs="$pkgs cron"
    if [ -n "$pkgs" ]; then
        log "Installing Entware packages:$pkgs"
        opkg update >/dev/null 2>&1 || warn "opkg update failed (continuing)"
        # shellcheck disable=SC2086
        opkg install $pkgs || die "opkg install$pkgs failed"
    fi
    [ -c /dev/net/tun ] || warn "/dev/net/tun нет: включите компонент «Модули ядра подсистемы Netfilter»/«Пакеты OPKG» и OpenVPN/WireGuard-клиент в прошивке Keenetic"
}

main_install() {
    require_root
    ensure_packages
    require_cmd ip iptables sha256sum
    command -v wget >/dev/null 2>&1 || command -v curl >/dev/null 2>&1 || die "Нужен wget или curl"

    log "=== Meridian-style VPN Installer for Keenetic/Entware ==="

    # Detect environment
    local arch
    arch=$(detect_arch) || exit 1
    log "Architecture: $arch"

    local lan_iface wan_iface lan_ip lan_cidr
    lan_iface=$(detect_lan_iface)
    wan_iface=$(detect_wan_iface)
    lan_ip=$(get_lan_ip "$lan_iface")
    lan_cidr=$(get_lan_cidr "$lan_iface")

    log "LAN: $lan_iface ($lan_ip, $lan_cidr)"
    log "WAN: $wan_iface"

    [ -z "$wan_iface" ] && die "Cannot detect WAN interface (no default route?)"

    # Find free link subnet
    read -r VPN_GW VPN_BE <<-RANGE
$(find_free_slash30)
RANGE
    log "Link subnet: $VPN_GW/30 (gw=$VPN_GW be=$VPN_BE)"

    # Unique install tag
    TAG=$(rand_hex)
    FW_OWNER="vpn-install:$TAG"
    log "Install tag: $TAG"

    # State directory
    mkdir -p "$STATE_DIR"

    # Persistent device ID
    local did_file="$STATE_DIR/device-id.txt"
    local device_id
    if [ -f "$did_file" ]; then
        device_id=$(cat "$did_file")
        log "Using existing device ID: $device_id"
    else
        device_id=$(get_device_id "$lan_iface")
        echo "$device_id" > "$did_file"
        log "Generated device ID: $device_id"
    fi

    # Read password: ENV → /dev/tty (работает и при `wget -O- | sh`)
    local password=""
    if [ -n "${ACTIVATION_KEY:-}" ]; then
        password="$ACTIVATION_KEY"
        log "Using activation key from ACTIVATION_KEY env var"
    elif [ -r /dev/tty ]; then
        printf "Enter your VPN activation key: "
        read -r password </dev/tty
    else
        read -r password
    fi
    [ -z "$password" ] && die "No activation key provided"

    # HW fingerprint
    local mac
    mac=$(cat "/sys/class/net/$lan_iface/address" 2>/dev/null | tr -d ':' | tr '[:upper:]' '[:lower:]')
    local hw_id
    hw_id=$(echo -n "meridian-hw-v1:$mac" | sha256sum | cut -c1-32)

    # API health check
    check_api_health

    # Authorize key
    log "Authorizing key with API..."
    local key
    key=$(authorize_key "$password" "$device_id" "$hw_id")
    log "Key authorized: ${key:0:8}..."
    echo "$key" > "$STATE_DIR/key"
    chmod 600 "$STATE_DIR/key"

    # Get relay links (peer address + transport tokens)
    log "Fetching relay links..."
    local relay_json
    relay_json=$(get_relay_links "$key" "$device_id")
    # Parse peer from JSON
    local peer
    peer=$(echo "$relay_json" | grep -o '"peer":"[^"]*"' | cut -d'"' -f4)
    [ -z "$peer" ] && peer="$VPN_SERVER_PEER"
    log "VPN peer: $peer"
    echo "$peer" > "$STATE_DIR/peer"

    # Save relay config
    echo "$relay_json" > "$STATE_DIR/relay-links.json"

    # Download VPN binary
    download_binary "vpn-core" "$arch"
    download_binary "vpn-panel" "$arch"

    # Write config
    cat > "$STATE_DIR/vpn.conf" << CONF_EOF
VPN_PEER="$peer"
VPN_RELAY="$VPN_SERVER_RELAY"
DEVICE_ID="$device_id"
LAN_IFACE="$lan_iface"
LAN_CIDR="$lan_cidr"
WAN_IFACE="$wan_iface"
TAG="$TAG"
CONF_EOF

    # Write supervisor and policy scripts
    write_supervisor "$peer" "$VPN_SERVER_RELAY" "$device_id" "$lan_iface" "$lan_cidr" "$wan_iface"
    write_policy_watcher "$lan_iface" "$lan_cidr"
    write_init_script
    write_panel_init "$lan_ip"

    # Enable IP forwarding
    echo 1 > /proc/sys/net/ipv4/ip_forward
    if ! grep -q "net.ipv4.ip_forward=1" /opt/etc/sysctl.conf 2>/dev/null; then
        echo "net.ipv4.ip_forward=1" >> /opt/etc/sysctl.conf
    fi

    # Режим маршрутизации: off (по умолчанию) | white (весь LAN через VPN) | black (только списки)
    # Применяет policy-watcher.sh. Меняется: VPN_MODE=white sh install.sh
    local vpn_mode="${VPN_MODE:-off}"
    printf '{"request_id":"install-%s","mode":"%s","prefixes":[]}\n' "$TAG" "$vpn_mode" \
        > "$STATE_DIR/policy-request.json"

    # Mark as ready
    touch "$STATE_DIR/install-ready"

    log ""
    log "=== Installation complete ==="
    log "Start VPN:   /opt/etc/init.d/S95vpn start"
    log "Stop VPN:    /opt/etc/init.d/S95vpn stop"
    log "Status:      /opt/etc/init.d/S95vpn status"
    log "Logs:        tail -f /var/log/vpn-core.log"
    log ""

    # Auto-start
    /opt/etc/init.d/S95vpn start
    /opt/etc/init.d/S96vpn-panel restart
    sleep 1
    log "Веб-панель: http://$lan_ip:$PANEL_PORT"
    "$STATE_DIR/policy-watcher.sh" || warn "policy-watcher: первичное применение режима не удалось"
    log "Режим маршрутизации: $vpn_mode (включить весь LAN через VPN: VPN_MODE=white)"
}

##############################################################################
# UNINSTALL
##############################################################################

main_uninstall() {
    require_root
    log "Uninstalling VPN..."

    # Stop supervisor
    "$STATE_DIR/supervisor.sh" stop 2>/dev/null || true
    /opt/etc/init.d/S95vpn stop 2>/dev/null || true

    # Load config for cleanup
    if [ -f "$STATE_DIR/vpn.conf" ]; then
        . "$STATE_DIR/vpn.conf"
        TAG="${TAG:-}"
        fw_cleanup "${TAG:+vpn-install:$TAG}"
    fi

    # Remove cron entry
    rm -f /opt/etc/cron.d/vpn

    # Remove init scripts
    /opt/etc/init.d/S96vpn-panel stop 2>/dev/null || true
    rm -f /opt/etc/init.d/S95vpn /opt/etc/init.d/S96vpn-panel

    log "VPN uninstalled. State directory preserved: $STATE_DIR"
    log "To fully remove: rm -rf $STATE_DIR"
}

##############################################################################
# ENTRY POINT
##############################################################################

case "${1:-install}" in
    install)   main_install ;;
    uninstall) main_uninstall ;;
    *)
        echo "Usage: $0 {install|uninstall}"
        exit 1
        ;;
esac

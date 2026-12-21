#!/bin/sh
# entrypoint.sh — VPN container entry point for Keenetic (analogous to meridian entrypoint.sh)
#
# Environment variables (set by installer / RouterOS equivalent):
#   VPN_PEER          — primary gateway address (host:port)
#   VPN_DEVICE_ID     — device identifier (32 hex chars)
#   VPN_RELAY         — fallback relay address (host:port)
#   M7_INGRESS_IFACE  — veth interface name from router side
#   M7_SOURCE_CIDR    — LAN client CIDR (e.g. 192.168.1.0/24)
#   M7_PANEL_BIND     — panel bind address:port (e.g. 192.168.0.1:18443)
#   M7_PANEL_AUTHORITY— panel authority host:port for TLS SNI
#   M7_PANEL_CIDR     — CIDR allowed to access panel
#   M7_READY_ID       — install tag (written to /state/stack-ready-<tag>)
#   CMD               — subcommand: "stack" (default) | "vpn-only"
#
# /state volume must be mounted from host, contains:
#   /state/key              — VPN key (password-file)
#   /state/ui-identity/     — TLS certs for panel
#   /state/policy-request.json — written by panel, read by watcher

set -e

STATE="/state"
TUN_IFACE="vpntun0"
RT_TABLE=197
FW_MARK=0xC1
LOG_PREFIX="[vpn-entry]"

log()  { echo "$LOG_PREFIX $*"; }
die()  { echo "$LOG_PREFIX [FATAL] $*" >&2; exit 1; }
diag() {
    # Write diagnostic marker to /state/diag-<tag>-<step>
    local step="$1"
    local tag="${M7_READY_ID:-unknown}"
    touch "${STATE}/diag-${tag}-${step}" 2>/dev/null || true
}

##############################################################################
# VALIDATE ENVIRONMENT
##############################################################################
validate_env() {
    log "Validating environment..."

    for var in VPN_PEER VPN_DEVICE_ID M7_INGRESS_IFACE M7_SOURCE_CIDR; do
        eval "val=\$$var"
        [ -n "$val" ] || die "Required env var missing: $var"
    done

    [ -f "${STATE}/key" ] || die "Password file not found: ${STATE}/key"
    [ -s "${STATE}/key" ] || die "Password file is empty: ${STATE}/key"

    log "  PEER=$VPN_PEER"
    log "  DEVICE_ID=$VPN_DEVICE_ID"
    log "  INGRESS=$M7_INGRESS_IFACE"
    log "  SOURCE_CIDR=$M7_SOURCE_CIDR"
}

##############################################################################
# FAIL-CLOSED FIREWALL (quarantine on ingress interface)
##############################################################################
install_quarantine() {
    local ingress="$M7_INGRESS_IFACE"
    local cidr="$M7_SOURCE_CIDR"

    log "Installing quarantine on $ingress ($cidr)"

    # Drop all traffic from LAN until VPN tunnel is up
    iptables -t raw -I PREROUTING -i "$ingress" -s "$cidr" -j DROP 2>/dev/null \
        || iptables -t raw -A PREROUTING -i "$ingress" -s "$cidr" -j DROP
    iptables -t raw -I PREROUTING -i "$ingress" -d "$cidr" -j DROP 2>/dev/null \
        || iptables -t raw -A PREROUTING -i "$ingress" -d "$cidr" -j DROP

    # IPv6: drop all forward on ingress
    ip6tables -t raw -I PREROUTING -i "$ingress" -j DROP 2>/dev/null || true

    log "Quarantine installed (fail-closed)"
}

remove_quarantine() {
    local ingress="$M7_INGRESS_IFACE"
    local cidr="$M7_SOURCE_CIDR"

    iptables -t raw -D PREROUTING -i "$ingress" -s "$cidr" -j DROP 2>/dev/null || true
    iptables -t raw -D PREROUTING -i "$ingress" -d "$cidr" -j DROP 2>/dev/null || true
    ip6tables -t raw -D PREROUTING -i "$ingress" -j DROP 2>/dev/null || true

    log "Quarantine removed"
}

##############################################################################
# START VPN CORE
##############################################################################
VPN_PID=""

start_vpn() {
    local peer="${1:-$VPN_PEER}"
    log "Starting vpn-core: peer=$peer tun=$TUN_IFACE device_id=$VPN_DEVICE_ID"

    /usr/local/bin/vpn-core \
        -mode raw \
        -tun "$TUN_IFACE" \
        -peer "$peer" \
        -device-id "$VPN_DEVICE_ID" \
        -password-file "${STATE}/key" &

    VPN_PID=$!
    log "vpn-core PID=$VPN_PID"
}

##############################################################################
# WAIT FOR TUN
##############################################################################
wait_for_tun() {
    local timeout="${1:-90}"
    local i=0
    log "Waiting for $TUN_IFACE (timeout ${timeout}s)..."
    while [ $i -lt "$timeout" ]; do
        local ip
        ip=$(ip addr show "$TUN_IFACE" 2>/dev/null | awk '/inet / { split($2,a,"/"); print a[1] }' | head -1)
        if [ -n "$ip" ]; then
            log "TUN UP: $TUN_IFACE -> $ip"
            return 0
        fi
        # Check if vpn-core is still alive
        if ! kill -0 "$VPN_PID" 2>/dev/null; then
            log "vpn-core exited unexpectedly"
            return 1
        fi
        sleep 1
        i=$((i+1))
    done
    log "TUN timeout after ${timeout}s"
    return 1
}

##############################################################################
# FORWARD SETUP (after TUN is up)
##############################################################################
setup_forward() {
    local ingress="$M7_INGRESS_IFACE"
    local cidr="$M7_SOURCE_CIDR"

    local tun_ip
    tun_ip=$(ip addr show "$TUN_IFACE" | awk '/inet / { split($2,a,"/"); print a[1] }' | head -1)
    [ -n "$tun_ip" ] || die "TUN has no IP after wait"

    log "Setting up forwarding: $ingress($cidr) -> $TUN_IFACE($tun_ip)"

    # Policy routing table
    ip route flush table "$RT_TABLE" 2>/dev/null || true
    ip route add blackhole default metric 254 table "$RT_TABLE"
    ip route add default via "$tun_ip" dev "$TUN_IFACE" metric 1 table "$RT_TABLE"
    ip rule add fwmark "$FW_MARK" table "$RT_TABLE" priority 100 2>/dev/null || true

    # Custom chains for mode dispatch
    for chain in vpn-black vpn-white; do
        iptables -t mangle -N "$chain" 2>/dev/null || iptables -t mangle -F "$chain"
    done

    # Entry point: LAN traffic → black chain by default (mode=off until panel sets it)
    iptables -t mangle -C PREROUTING -i "$ingress" -s "$cidr" -j vpn-black 2>/dev/null \
        || iptables -t mangle -A PREROUTING -i "$ingress" -s "$cidr" -j vpn-black

    # Allow VPN-marked traffic through FORWARD
    iptables -t filter -C FORWARD -i "$ingress" -o "$TUN_IFACE" \
        -m mark --mark "$FW_MARK" -j ACCEPT 2>/dev/null \
        || iptables -t filter -A FORWARD -i "$ingress" -o "$TUN_IFACE" \
            -m mark --mark "$FW_MARK" -j ACCEPT

    iptables -t filter -C FORWARD -i "$TUN_IFACE" -o "$ingress" \
        -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null \
        || iptables -t filter -A FORWARD -i "$TUN_IFACE" -o "$ingress" \
            -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

    # NAT
    iptables -t nat -C POSTROUTING -o "$TUN_IFACE" -s "$cidr" -j MASQUERADE 2>/dev/null \
        || iptables -t nat -A POSTROUTING -o "$TUN_IFACE" -s "$cidr" -j MASQUERADE

    log "Forwarding rules installed"
}

##############################################################################
# PANEL SETUP
##############################################################################
start_panel() {
    [ -x /usr/local/bin/vpn-panel ] || { log "vpn-panel not found, skipping"; return; }
    [ -n "${M7_PANEL_BIND:-}" ] || { log "M7_PANEL_BIND not set, skipping panel"; return; }

    log "Starting vpn-panel: bind=$M7_PANEL_BIND"
    /usr/local/bin/vpn-panel \
        -bind "$M7_PANEL_BIND" \
        -state "${STATE}" \
        -cidr "${M7_PANEL_CIDR:-$M7_SOURCE_CIDR}" &
    PANEL_PID=$!
    log "vpn-panel PID=$PANEL_PID"
    diag "panel"
}

start_panel_edge() {
    [ -x /usr/local/bin/vpn-panel-edge ] || return
    [ -n "${M7_PANEL_AUTHORITY:-}" ] || return
    [ -f "${STATE}/ui-identity/panel.crt" ] || return

    log "Starting vpn-panel-edge: authority=$M7_PANEL_AUTHORITY"
    /usr/local/bin/vpn-panel-edge \
        -bind "${M7_PANEL_BIND:-0.0.0.0:18443}" \
        -authority "$M7_PANEL_AUTHORITY" \
        -cert "${STATE}/ui-identity/panel.crt" \
        -key  "${STATE}/ui-identity/panel.key" \
        -upstream "127.0.0.1:18080" &
    EDGE_PID=$!
    log "vpn-panel-edge PID=$EDGE_PID"
}

##############################################################################
# HEALTH MONITOR
##############################################################################
PANEL_PID=""
EDGE_PID=""

monitor_health() {
    local tag="${M7_READY_ID:-}"
    local ready_file="${STATE}/stack-ready-${tag}"

    # Write ready marker
    if [ -n "$tag" ]; then
        touch "$ready_file"
        log "Stack ready: $ready_file"
        diag "tun-ready"
    fi

    # Monitor all processes
    log "Health monitor started"
    while true; do
        sleep 10

        # Check vpn-core
        if ! kill -0 "$VPN_PID" 2>/dev/null; then
            log "vpn-core (PID=$VPN_PID) died — attempting restart"
            diag "engine-stopped"
            # Re-enter quarantine
            install_quarantine
            start_vpn "$VPN_PEER"
            if wait_for_tun 60; then
                setup_forward
                remove_quarantine
                diag "tun-ready"
            else
                log "Reconnect failed, trying relay..."
                kill "$VPN_PID" 2>/dev/null || true
                start_vpn "${VPN_RELAY:-$VPN_PEER}"
                if wait_for_tun 60; then
                    setup_forward
                    remove_quarantine
                    diag "tun-ready"
                else
                    log "Relay also failed — staying in quarantine"
                    diag "peer-failed"
                fi
            fi
        fi

        # Check panel (optional)
        if [ -n "$PANEL_PID" ] && ! kill -0 "$PANEL_PID" 2>/dev/null; then
            log "vpn-panel died (PID=$PANEL_PID), restarting..."
            diag "panel-exited"
            start_panel
        fi

        # Check edge proxy (optional)
        if [ -n "$EDGE_PID" ] && ! kill -0 "$EDGE_PID" 2>/dev/null; then
            log "vpn-panel-edge died (PID=$EDGE_PID), restarting..."
            diag "edge-exited"
            start_panel_edge
        fi

        # Check TUN still has IP
        ip addr show "$TUN_IFACE" 2>/dev/null | grep -q 'inet ' || {
            log "TUN $TUN_IFACE lost IP"
            diag "tun-timeout"
        }
    done
}

##############################################################################
# CLEANUP ON EXIT
##############################################################################
cleanup() {
    log "Shutting down..."
    kill "$VPN_PID"   2>/dev/null || true
    kill "$PANEL_PID" 2>/dev/null || true
    kill "$EDGE_PID"  2>/dev/null || true
    remove_quarantine
    ip link del "$TUN_IFACE" 2>/dev/null || true
    log "Shutdown complete"
}
trap cleanup EXIT INT TERM

##############################################################################
# MAIN
##############################################################################
CMD="${CMD:-stack}"
log "Starting entrypoint: cmd=$CMD"
diag "stack"

validate_env

# Enable IPv4 forwarding inside container
echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true

case "$CMD" in
    stack)
        install_quarantine
        diag "vpn-supervisor"

        start_vpn "$VPN_PEER"

        if wait_for_tun 90; then
            setup_forward
            remove_quarantine

            # Start panel components (best-effort)
            if [ -f "${STATE}/ui-identity/panel.crt" ]; then
                diag "identity-ok"
                start_panel
                start_panel_edge
            else
                diag "identity-invalid"
                log "No panel TLS identity found, skipping panel"
            fi

            monitor_health
        else
            diag "peer-unavailable"
            log "Primary peer failed, trying relay..."
            kill "$VPN_PID" 2>/dev/null || true
            start_vpn "${VPN_RELAY:-$VPN_PEER}"
            if wait_for_tun 90; then
                setup_forward
                remove_quarantine
                start_panel
                start_panel_edge
                monitor_health
            else
                diag "peer-failed"
                die "Failed to establish VPN via both primary and relay"
            fi
        fi
        ;;

    vpn-only)
        # Minimal mode: just bring up the tunnel, no panel
        install_quarantine
        start_vpn "$VPN_PEER"
        wait_for_tun 90 || die "TUN did not come up"
        setup_forward
        remove_quarantine
        diag "tun-ready"
        monitor_health
        ;;

    *)
        die "Unknown CMD: $CMD"
        ;;
esac

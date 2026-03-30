#!/usr/bin/env bash
# =============================================================================
#  netopt.sh — Network Optimizer 2026
#  Author   : sh13y
#  Version  : 2.0.0
#  License  : MIT
# =============================================================================
# A lightweight, intelligent Bash script to improve network performance on
# modern Linux systems. Supports BBR / BBR3, CAKE / fq_codel, adaptive sysctl
# tuning, MTU discovery, DNS hardening, and full backup / restore.
# =============================================================================

set -euo pipefail
IFS=$'\n\t'

# ── Colours ──────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
MAGENTA='\033[0;35m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

# ── Constants ─────────────────────────────────────────────────────────────────
readonly SCRIPT_VERSION="2.0.0"
readonly SCRIPT_NAME="netopt"
readonly LOG_FILE="/var/log/${SCRIPT_NAME}.log"
readonly BACKUP_DIR="/etc/${SCRIPT_NAME}-backups"
readonly SYSCTL_CONF="/etc/sysctl.conf"
readonly SYSCTL_DROP="/etc/sysctl.d/99-${SCRIPT_NAME}.conf"

# ── Logging ───────────────────────────────────────────────────────────────────
log()  { echo -e "$(date '+%F %T') [INFO]  $*" | tee -a "$LOG_FILE"; }
warn() { echo -e "$(date '+%F %T') [WARN]  $*" | tee -a "$LOG_FILE"; }
err()  { echo -e "$(date '+%F %T') [ERROR] $*" | tee -a "$LOG_FILE" >&2; }
die()  { err "$*"; exit 1; }

# ── Privilege check ───────────────────────────────────────────────────────────
[[ "$EUID" -eq 0 ]] || die "Please run as root (sudo $0)"

# ── Ensure log / backup dirs exist ────────────────────────────────────────────
mkdir -p "$BACKUP_DIR"
touch "$LOG_FILE"

# =============================================================================
#  HEADER / LOGO
# =============================================================================
print_logo() {
    echo -e "\n${CYAN}${BOLD}"
    cat <<'EOF'
   _____ _    _ __ ______     __
  / ____| |  | /_ |___ \ \   / /
 | (___ | |__| || | __) \ \_/ / 
  \___ \|  __  || ||__ < \   /  
  ____) | |  | || |___) | | |   
 |_____/|_|  |_||_|____/  |_|   
                                 network optimizer
EOF
    echo -e "${NC}"
    echo -e "  ${DIM}by sh13y  •  v${SCRIPT_VERSION}  •  2026 edition${NC}\n"
}

show_header() {
    clear
    print_logo

    local os_info kernel uptime_str ip_addr cpu_model arch mem_usage load_avg bbr_status

    os_info=$(grep '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2 | tr -d '"' || echo "Unknown")
    kernel=$(uname -r)
    uptime_str=$(uptime -p 2>/dev/null || uptime | awk '{print $3,$4}' | tr -d ',')
    ip_addr=$(hostname -I 2>/dev/null | awk '{print $1}')
    cpu_model=$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2 | xargs || echo "Unknown")
    arch=$(uname -m)
    mem_usage=$(free -h | awk '/^Mem:/{print $3" / "$2}')
    load_avg=$(uptime | awk -F'load average:' '{print $2}' | sed 's/^ //')
    bbr_status=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")

    echo -e "${BLUE}══════════════════════════════════════════════${NC}"
    printf "  ${GREEN}%-16s${NC} %s\n" "Hostname"   "$(hostname)"
    printf "  ${GREEN}%-16s${NC} %s\n" "OS"         "$os_info"
    printf "  ${GREEN}%-16s${NC} %s\n" "Kernel"     "$kernel"
    printf "  ${GREEN}%-16s${NC} %s\n" "Uptime"     "$uptime_str"
    printf "  ${GREEN}%-16s${NC} %s\n" "IP Address" "$ip_addr"
    printf "  ${GREEN}%-16s${NC} %s\n" "CPU"        "$cpu_model"
    printf "  ${GREEN}%-16s${NC} %s\n" "Arch"       "$arch"
    printf "  ${GREEN}%-16s${NC} %s\n" "Memory"     "$mem_usage"
    printf "  ${GREEN}%-16s${NC} %s\n" "Load Avg"   "$load_avg"
    printf "  ${GREEN}%-16s${NC} %s\n" "TCP CC"     "$bbr_status"
    echo -e "${BLUE}══════════════════════════════════════════════${NC}\n"
}

# =============================================================================
#  HELPERS
# =============================================================================
press_any_key() {
    echo
    read -rn1 -p "  Press any key to continue..." _
    echo
}

confirm() {
    # confirm "message" → returns 0 for yes, 1 for no
    local msg="${1:-Are you sure?}"
    read -rp "  ${YELLOW}${msg} [y/N]: ${NC}" ans
    [[ "${ans,,}" == "y" ]]
}

# ── Backup a file with timestamp ──────────────────────────────────────────────
backup_file() {
    local src="$1"
    local ts; ts=$(date '+%Y%m%d_%H%M%S')
    local dst="${BACKUP_DIR}/$(basename "$src").${ts}.bak"
    if [[ -f "$src" ]]; then
        cp "$src" "$dst"
        log "Backed up $src → $dst"
        echo -e "  ${DIM}Backup: $dst${NC}"
    fi
}

# ── Kernel module check ───────────────────────────────────────────────────────
module_loaded() { lsmod | grep -q "^$1[[:space:]]"; }

# ── Detect best available TCP congestion control ─────────────────────────────
detect_best_cc() {
    local available
    available=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || echo "")
    for cc in bbr3 bbr2 bbr cubic; do
        if echo "$available" | grep -qw "$cc"; then
            echo "$cc"
            return
        fi
    done
    echo "cubic"
}

# ── Detect best available queueing discipline ─────────────────────────────────
detect_best_qdisc() {
    # cake requires kernel ≥ 4.19 and the sch_cake module
    if tc qdisc add dev lo root cake 2>/dev/null; then
        tc qdisc del dev lo root 2>/dev/null || true
        echo "cake"
    else
        echo "fq_codel"
    fi
}

# =============================================================================
#  FIX /etc/hosts
# =============================================================================
fix_etc_hosts() {
    local hosts="/etc/hosts"
    echo -e "\n${YELLOW}  Fixing /etc/hosts …${NC}"
    backup_file "$hosts"

    local hn; hn=$(hostname)
    if ! grep -qw "$hn" "$hosts"; then
        echo "127.0.1.1  $hn" >> "$hosts"
        log "Added 127.0.1.1 $hn to $hosts"
        echo -e "  ${GREEN}✓ Hostname entry added.${NC}"
    else
        echo -e "  ${DIM}Hostname entry already present.${NC}"
    fi
}

# =============================================================================
#  DNS HARDENING
# =============================================================================
fix_dns() {
    echo -e "\n${YELLOW}  Configuring DNS …${NC}"

    # Prefer systemd-resolved drop-in if available
    if systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        local drop="/etc/systemd/resolved.conf.d/99-${SCRIPT_NAME}.conf"
        mkdir -p "$(dirname "$drop")"
        cat > "$drop" <<EOF
[Resolve]
DNS=1.1.1.2#security.cloudflare-dns.com 9.9.9.9#dns.quad9.net
FallbackDNS=1.0.0.2#security.cloudflare-dns.com 149.112.112.9#dns.quad9.net
DNSOverTLS=opportunistic
DNSSEC=allow-downgrade
EOF
        systemctl restart systemd-resolved
        log "Configured systemd-resolved with DoT (Cloudflare + Quad9)"
        echo -e "  ${GREEN}✓ systemd-resolved updated (DoT enabled).${NC}"
    else
        # Fallback: plain resolv.conf
        local rc="/etc/resolv.conf"
        backup_file "$rc"
        # Unlink if symlink (common with systemd)
        [[ -L "$rc" ]] && { warn "Unlinking $rc symlink for plain config"; rm "$rc"; }
        cat > "$rc" <<EOF
# Managed by ${SCRIPT_NAME} v${SCRIPT_VERSION}
nameserver 1.1.1.2
nameserver 9.9.9.9
nameserver 1.0.0.2
options edns0 trust-ad rotate
EOF
        log "Updated /etc/resolv.conf with Cloudflare + Quad9"
        echo -e "  ${GREEN}✓ /etc/resolv.conf updated.${NC}"
    fi
}

# =============================================================================
#  FORCE IPv4 FOR APT
# =============================================================================
force_ipv4_apt() {
    local cfg="/etc/apt/apt.conf.d/99-${SCRIPT_NAME}-ipv4"
    if [[ -f "$cfg" ]]; then
        echo -e "  ${DIM}IPv4-force APT config already present.${NC}"
        return 0
    fi
    echo 'Acquire::ForceIPv4 "true";' > "$cfg"
    log "Created $cfg"
    echo -e "  ${GREEN}✓ APT forced to IPv4.${NC}"
}

# =============================================================================
#  FULL SYSTEM UPDATE
# =============================================================================
full_update_upgrade() {
    echo -e "\n${YELLOW}  Updating & upgrading packages …${NC}"
    local apt_opts=(-o Acquire::ForceIPv4=true -o Dpkg::Options::=--force-confdef
                    -o Dpkg::Options::=--force-confold)
    DEBIAN_FRONTEND=noninteractive apt-get "${apt_opts[@]}" update -qq
    DEBIAN_FRONTEND=noninteractive apt-get "${apt_opts[@]}" upgrade -y -qq
    DEBIAN_FRONTEND=noninteractive apt-get "${apt_opts[@]}" dist-upgrade -y -qq
    DEBIAN_FRONTEND=noninteractive apt-get "${apt_opts[@]}" autoremove -y -qq
    apt-get autoclean -qq
    log "System update/upgrade complete"
    echo -e "  ${GREEN}✓ System is up to date.${NC}"
}

# =============================================================================
#  GATHER HARDWARE INFO
# =============================================================================
gather_system_info() {
    CPU_CORES=$(nproc)
    TOTAL_RAM=$(free -m | awk '/Mem:/{print $2}')
    TOTAL_RAM_KB=$(free -k | awk '/Mem:/{print $2}')
    echo -e "\n  ${GREEN}CPU Cores : ${CPU_CORES}${NC}"
    echo -e   "  ${GREEN}Total RAM : ${TOTAL_RAM} MB${NC}\n"
}

# =============================================================================
#  LOAD BBR KERNEL MODULE
# =============================================================================
enable_bbr_module() {
    local cc="$1"
    # BBR3 lives in tcp_bbr module on most kernels; bbr2 may need tcp_bbr2
    local mod="tcp_bbr"
    [[ "$cc" == "bbr2" ]] && mod="tcp_bbr2"
    if ! module_loaded "$mod"; then
        modprobe "$mod" 2>/dev/null && log "Loaded kernel module: $mod" || \
            warn "Could not load $mod — kernel may already include it built-in"
    fi
    # Make it persistent
    echo "$mod" >> /etc/modules-load.d/"${SCRIPT_NAME}".conf 2>/dev/null || true
}

# =============================================================================
#  APPLY SYSCTL TUNING
# =============================================================================
apply_sysctl() {
    echo -e "\n${YELLOW}  Writing sysctl tuning …${NC}"
    backup_file "$SYSCTL_CONF"
    [[ -f "$SYSCTL_DROP" ]] && backup_file "$SYSCTL_DROP"

    # ── Dynamic sizing based on RAM & CPUs ────────────────────────────────────
    local rmem_max wmem_max netdev_backlog tcp_mem qdisc

    if   (( TOTAL_RAM < 1024 )); then
        rmem_max=1048576;  wmem_max=1048576;  netdev_backlog=50000
        tcp_mem="786432 1048576 2097152"
    elif (( TOTAL_RAM < 2048 )); then
        rmem_max=2097152;  wmem_max=2097152;  netdev_backlog=100000
        tcp_mem="2097152 4194304 8388608"
    elif (( TOTAL_RAM < 4096 )); then
        rmem_max=4194304;  wmem_max=4194304;  netdev_backlog=200000
        tcp_mem="4194304 8388608 16777216"
    elif (( TOTAL_RAM < 8192 )); then
        rmem_max=8388608;  wmem_max=8388608;  netdev_backlog=300000
        tcp_mem="8388608 16777216 33554432"
    else
        rmem_max=16777216; wmem_max=16777216; netdev_backlog=500000
        tcp_mem="16777216 33554432 67108864"
    fi

    local tcp_rmem="4096 87380 ${rmem_max}"
    local tcp_wmem="4096 65536 ${wmem_max}"
    local cc; cc=$(detect_best_cc)
    qdisc=$(detect_best_qdisc)

    enable_bbr_module "$cc"

    log "Applying: cc=$cc qdisc=$qdisc rmem=$rmem_max wmem=$wmem_max backlog=$netdev_backlog"

    # ── Write the drop-in (preferred over overwriting sysctl.conf) ────────────
    cat > "$SYSCTL_DROP" <<EOF
# ============================================================
#  ${SCRIPT_NAME} v${SCRIPT_VERSION} — generated $(date '+%F %T')
# ============================================================

## ── Filesystem ────────────────────────────────────────────
fs.file-max                             = 67108864
fs.inotify.max_user_watches             = 524288

## ── Kernel ────────────────────────────────────────────────
kernel.panic                            = 10
kernel.pid_max                          = 4194304
kernel.sched_migration_cost_ns          = 5000000

## ── Virtual memory ────────────────────────────────────────
vm.dirty_ratio                          = 10
vm.dirty_background_ratio               = 5
vm.min_free_kbytes                      = 131072
vm.swappiness                           = 10
vm.vfs_cache_pressure                   = 50
vm.overcommit_memory                    = 1

## ── Network core ──────────────────────────────────────────
net.core.default_qdisc                  = ${qdisc}
net.core.netdev_max_backlog             = ${netdev_backlog}
net.core.netdev_budget                  = 600
net.core.netdev_budget_usecs            = 8000
net.core.optmem_max                     = 65536
net.core.somaxconn                      = 65536
net.core.rmem_max                       = ${rmem_max}
net.core.rmem_default                   = 524288
net.core.wmem_max                       = ${wmem_max}
net.core.wmem_default                   = 524288

## ── TCP ───────────────────────────────────────────────────
net.ipv4.tcp_rmem                       = ${tcp_rmem}
net.ipv4.tcp_wmem                       = ${tcp_wmem}
net.ipv4.tcp_mem                        = ${tcp_mem}
net.ipv4.tcp_congestion_control         = ${cc}
net.ipv4.tcp_fin_timeout                = 15
net.ipv4.tcp_keepalive_time             = 600
net.ipv4.tcp_keepalive_probes           = 7
net.ipv4.tcp_keepalive_intvl            = 30
net.ipv4.tcp_max_orphans                = 1048576
net.ipv4.tcp_max_syn_backlog            = 262144
net.ipv4.tcp_max_tw_buckets             = 1440000
net.ipv4.tcp_mtu_probing                = 1
net.ipv4.tcp_notsent_lowat              = 16384
net.ipv4.tcp_retries2                   = 8
net.ipv4.tcp_sack                       = 1
net.ipv4.tcp_dsack                      = 1
net.ipv4.tcp_fack                       = 0
net.ipv4.tcp_slow_start_after_idle      = 0
net.ipv4.tcp_window_scaling             = 1
net.ipv4.tcp_adv_win_scale              = -2
net.ipv4.tcp_ecn                        = 1
net.ipv4.tcp_ecn_fallback               = 1
net.ipv4.tcp_syncookies                 = 1
net.ipv4.tcp_tw_reuse                   = 1
net.ipv4.tcp_fastopen                   = 3
net.ipv4.tcp_rfc1337                    = 1
net.ipv4.tcp_timestamps                 = 1
net.ipv4.tcp_low_latency                = 0

## ── UDP ───────────────────────────────────────────────────
net.ipv4.udp_mem                        = 65536 131072 262144
net.ipv4.udp_rmem_min                   = 8192
net.ipv4.udp_wmem_min                   = 8192

## ── Port range & routing ──────────────────────────────────
net.ipv4.ip_local_port_range            = 1024 65535
net.ipv4.ip_local_reserved_ports        = 
net.ipv4.conf.all.rp_filter             = 2
net.ipv4.conf.default.rp_filter         = 2
net.ipv4.conf.all.accept_source_route   = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv4.ip_forward                     = 1

## ── ARP / neighbour ───────────────────────────────────────
net.ipv4.neigh.default.gc_thresh1       = 512
net.ipv4.neigh.default.gc_thresh2       = 2048
net.ipv4.neigh.default.gc_thresh3       = 16384
net.ipv4.neigh.default.gc_stale_time    = 60
net.ipv4.conf.default.arp_announce      = 2
net.ipv4.conf.lo.arp_announce           = 2
net.ipv4.conf.all.arp_announce          = 2

## ── IPv6 ──────────────────────────────────────────────────
net.ipv6.conf.all.accept_ra             = 2
net.ipv6.conf.default.accept_ra         = 2

## ── UNIX sockets ──────────────────────────────────────────
net.unix.max_dgram_qlen                 = 512
EOF

    sysctl --system > /dev/null 2>&1 && \
        echo -e "  ${GREEN}✓ sysctl applied via ${SYSCTL_DROP}${NC}" || \
        { err "sysctl --system failed"; return 1; }

    echo -e "  ${CYAN}  CC: ${cc}  |  qdisc: ${qdisc}  |  rmem: $(( rmem_max / 1048576 )) MB${NC}"
    log "sysctl tuning complete"
}

# =============================================================================
#  INTELLIGENT OPTIMIZATIONS (master function)
# =============================================================================
intelligent_settings() {
    echo -e "\n${BOLD}${CYAN}  ── Applying Intelligent Optimizations ──${NC}\n"

    fix_etc_hosts
    fix_dns
    force_ipv4_apt

    echo
    if confirm "Run full apt update/upgrade? (may take a while)"; then
        full_update_upgrade
    fi

    gather_system_info
    apply_sysctl
    tune_interfaces

    log "Intelligent optimizations complete"
    echo -e "\n  ${GREEN}${BOLD}All optimizations applied.${NC}\n"
    prompt_reboot
}

# =============================================================================
#  INTERFACE TUNING (txqueuelen, offloads, IRQ balancing hint)
# =============================================================================
tune_interfaces() {
    echo -e "\n${YELLOW}  Tuning network interfaces …${NC}"
    local ifaces
    mapfile -t ifaces < <(ip -o link show | awk -F': ' '{print $2}' | grep -v '^lo$')

    for iface in "${ifaces[@]}"; do
        # Bump TX queue length for high-throughput links
        ip link set dev "$iface" txqueuelen 10000 2>/dev/null || true
        # Enable generic offloads where supported
        ethtool -K "$iface" gso on gro on tso on 2>/dev/null || true
        echo -e "  ${DIM}  [$iface] txqueuelen=10000, GSO/GRO/TSO enabled${NC}"
    done
    log "Interface tuning complete for: ${ifaces[*]}"
    echo -e "  ${GREEN}✓ Interface tuning done.${NC}"
}

# =============================================================================
#  MTU DISCOVERY
# =============================================================================
find_best_mtu() {
    echo -e "\n${BOLD}${CYAN}  ── MTU Discovery ──${NC}\n"

    local probe_host="${1:-8.8.8.8}"
    local low=576 high=9000 optimal=576

    read -rp "  Probe host [default: ${probe_host}]: " user_host
    [[ -n "$user_host" ]] && probe_host="$user_host"

    echo -e "  ${YELLOW}Probing $probe_host …${NC}"

    if ! ping -c1 -W2 "$probe_host" &>/dev/null; then
        echo -e "  ${RED}✗ $probe_host unreachable.${NC}"
        press_any_key; return 1
    fi

    # Binary search
    while (( low <= high )); do
        local mid=$(( (low + high) / 2 ))
        local payload=$(( mid - 28 ))   # 20 IP + 8 ICMP
        if ping -M do -s "$payload" -c1 -W1 "$probe_host" &>/dev/null; then
            optimal=$mid
            low=$(( mid + 1 ))
        else
            high=$(( mid - 1 ))
        fi
    done

    echo -e "  ${GREEN}✓ Optimal MTU: ${BOLD}${optimal}${NC}${GREEN} bytes${NC}"
    log "MTU discovery for $probe_host → $optimal bytes"

    echo
    local iface
    read -rp "  Interface to configure (leave blank to skip): " iface
    if [[ -n "$iface" ]]; then
        if ip link show dev "$iface" &>/dev/null; then
            ip link set dev "$iface" mtu "$optimal"
            log "Set MTU $optimal on $iface"
            echo -e "  ${GREEN}✓ MTU ${optimal} set on ${iface}.${NC}"
        else
            echo -e "  ${RED}✗ Interface '$iface' not found.${NC}"
        fi
    fi

    press_any_key
}

# =============================================================================
#  NETWORK HEALTH REPORT
# =============================================================================
network_report() {
    echo -e "\n${BOLD}${CYAN}  ── Network Health Report ──${NC}\n"

    echo -e "  ${YELLOW}TCP Congestion Control:${NC}"
    echo -e "    Active   : $(sysctl -n net.ipv4.tcp_congestion_control)"
    echo -e "    Available: $(sysctl -n net.ipv4.tcp_available_congestion_control)"

    echo -e "\n  ${YELLOW}Queueing Discipline:${NC}"
    echo -e "    Default  : $(sysctl -n net.core.default_qdisc)"

    echo -e "\n  ${YELLOW}Buffer Sizes (current kernel):${NC}"
    printf "    %-20s %s\n" "rmem_max" "$(sysctl -n net.core.rmem_max)"
    printf "    %-20s %s\n" "wmem_max" "$(sysctl -n net.core.wmem_max)"
    printf "    %-20s %s\n" "tcp_rmem" "$(sysctl -n net.ipv4.tcp_rmem)"
    printf "    %-20s %s\n" "tcp_wmem" "$(sysctl -n net.ipv4.tcp_wmem)"

    echo -e "\n  ${YELLOW}Active Connections:${NC}"
    ss -s 2>/dev/null | head -10 | sed 's/^/    /'

    echo -e "\n  ${YELLOW}Interfaces:${NC}"
    ip -brief addr show 2>/dev/null | sed 's/^/    /'

    echo -e "\n  ${YELLOW}Latency to 1.1.1.1:${NC}"
    ping -c4 -q 1.1.1.1 2>/dev/null | tail -2 | sed 's/^/    /' || echo "    ping failed"

    echo -e "\n  ${YELLOW}Log tail (${LOG_FILE}):${NC}"
    tail -5 "$LOG_FILE" 2>/dev/null | sed 's/^/    /' || echo "    no log yet"

    press_any_key
}

# =============================================================================
#  RESTORE ORIGINAL SETTINGS
# =============================================================================
restore_original() {
    echo -e "\n${BOLD}${CYAN}  ── Restore Original Settings ──${NC}\n"

    # Show available backups
    local backups=()
    mapfile -t backups < <(ls -1t "${BACKUP_DIR}/"*.bak 2>/dev/null)

    if [[ ${#backups[@]} -eq 0 ]]; then
        echo -e "  ${RED}No backups found in ${BACKUP_DIR}.${NC}"
        press_any_key; return 1
    fi

    echo -e "  ${YELLOW}Available backups:${NC}"
    local i=1
    for b in "${backups[@]}"; do
        printf "    ${GREEN}%2d)${NC} %s\n" "$i" "$(basename "$b")"
        (( i++ ))
    done

    echo
    read -rp "  Enter number to restore (or 0 to cancel): " sel
    [[ "$sel" == "0" || -z "$sel" ]] && return 0

    local chosen="${backups[$(( sel - 1 ))]}"
    [[ -z "$chosen" ]] && { echo -e "  ${RED}Invalid selection.${NC}"; press_any_key; return 1; }

    local target
    # Derive original path from backup name, stripping the timestamp suffix
    target=$(echo "$chosen" | sed 's/\.[0-9]\{8\}_[0-9]\{6\}\.bak$//')
    # But backups live in BACKUP_DIR, so rebuild the real path
    local base; base=$(basename "$chosen")
    # Remove timestamp + .bak
    local orig_name; orig_name=$(echo "$base" | sed 's/\.[0-9]\{8\}_[0-9]\{6\}\.bak$//')
    target="/${orig_name//\./\/}"

    # Special case: top-level /etc files
    case "$orig_name" in
        etc.sysctl.conf)             target="/etc/sysctl.conf" ;;
        etc.resolv.conf)             target="/etc/resolv.conf" ;;
        etc.hosts)                   target="/etc/hosts" ;;
        etc.sysctl.d.99-${SCRIPT_NAME}.conf) target="$SYSCTL_DROP" ;;
        *) target="/$(echo "$orig_name" | tr '.' '/')" ;;
    esac

    echo -e "  Restoring ${chosen} → ${target}"
    if confirm "Confirm restore?"; then
        cp "$chosen" "$target"
        sysctl --system > /dev/null 2>&1 || true
        log "Restored $target from $chosen"
        echo -e "  ${GREEN}✓ Restored successfully.${NC}"
        prompt_reboot
    fi
}

# =============================================================================
#  REBOOT PROMPT
# =============================================================================
prompt_reboot() {
    echo
    if confirm "Reboot now for all changes to take full effect?"; then
        log "Rebooting…"
        echo -e "  ${YELLOW}Rebooting …${NC}"
        sleep 2
        reboot
    else
        echo -e "  ${DIM}Reboot skipped. Remember to reboot later.${NC}"
        press_any_key
    fi
}

# =============================================================================
#  MAIN MENU
# =============================================================================
show_menu() {
    while true; do
        show_header
        echo -e "  ${CYAN}${BOLD}What would you like to do?${NC}\n"
        echo -e "  ${GREEN}1)${NC}  Apply Intelligent Optimizations  ${DIM}(BBR, sysctl, DNS, interfaces)${NC}"
        echo -e "  ${GREEN}2)${NC}  Find Optimal MTU"
        echo -e "  ${GREEN}3)${NC}  Network Health Report"
        echo -e "  ${GREEN}4)${NC}  Restore from Backup"
        echo -e "  ${RED}0)${NC}  Exit"
        echo
        read -rp "  ${BOLD}Choice: ${NC}" choice
        echo

        case "$choice" in
            1) intelligent_settings ;;
            2) find_best_mtu ;;
            3) network_report ;;
            4) restore_original ;;
            0) log "Exited normally"; echo -e "  ${YELLOW}Goodbye.${NC}\n"; exit 0 ;;
            *) echo -e "  ${RED}Invalid option.${NC}"; sleep 1 ;;
        esac
    done
}

# ── Entry point ───────────────────────────────────────────────────────────────
log "======== ${SCRIPT_NAME} v${SCRIPT_VERSION} started (kernel $(uname -r)) ========"
show_menu

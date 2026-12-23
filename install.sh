#!/usr/bin/env bash
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "Please run as root (sudo -i)"
    exit 1
fi

# ───────── Edit Only This Section (GitHub or Custom Site) ─────────
REPO_RAW="https://raw.githubusercontent.com/mhdihmd-code/neco-gre/main"
BACKHAUL_AMD64_URL="${REPO_RAW}/backhaul_amd64.tar.gz"
BACKHAUL_ARM64_URL="${REPO_RAW}/backhaul_arm64.tar.gz"
# ───────────────────────────────────────────────────────────────────

BIN_PATH="/usr/local/bin/neco-gre"
BACKHAUL_BIN="/usr/local/bin/neco-backhaul"
CONF_DIR="/etc/neco-gre"
CONF_FILE="$CONF_DIR/tunnels.conf"
REPO_CONF="$CONF_DIR/repo.conf"
SVC_FILE="/etc/systemd/system/neco-gre.service"

mkdir -p "$CONF_DIR" /usr/local/bin
touch "$CONF_FILE"

cat << REPO_EOF > "$REPO_CONF"
REPO_RAW="${REPO_RAW}"
INSTALL_URL="${REPO_RAW}/install.sh"
BACKHAUL_AMD64_URL="${BACKHAUL_AMD64_URL}"
BACKHAUL_ARM64_URL="${BACKHAUL_ARM64_URL}"
REPO_EOF

cat << 'NECO_EOF' > "$BIN_PATH"
#!/usr/bin/env bash
set -u

export LC_ALL=C.UTF-8 2>/dev/null || export LANG=C.UTF-8 2>/dev/null || true

CYAN=$(tput setaf 6 2>/dev/null || printf '\e[36m')
BLUE=$(tput setaf 4 2>/dev/null || printf '\e[34m')
MAGENTA=$(tput setaf 5 2>/dev/null || printf '\e[35m')
YELLOW=$(tput setaf 3 2>/dev/null || printf '\e[33m')
GREEN=$(tput setaf 2 2>/dev/null || printf '\e[32m')
RED=$(tput setaf 1 2>/dev/null || printf '\e[31m')
BOLD=$(tput bold 2>/dev/null || printf '\e[1m')
DIM=$(tput dim 2>/dev/null || printf '\e[2m')
RESET=$(tput sgr0 2>/dev/null || printf '\e[0m')
NC="$RESET"

REPO_RAW="https://raw.githubusercontent.com/mhdihmd-code/neco-gre/main"
INSTALL_URL="${REPO_RAW}/install.sh"
BACKHAUL_AMD64_URL="${REPO_RAW}/backhaul_amd64.tar.gz"
BACKHAUL_ARM64_URL="${REPO_RAW}/backhaul_arm64.tar.gz"
[ -f /etc/neco-gre/repo.conf ] && . /etc/neco-gre/repo.conf

BIN_PATH="/usr/local/bin/neco-gre"
CONF_DIR="/etc/neco-gre"
CONF_FILE="$CONF_DIR/tunnels.conf"
SVC_FILE="/etc/systemd/system/neco-gre.service"

BH_VERSION="v0.6.0-neco"
BH_DIR="/root/backhaul-core"
SERVICE_DIR="/etc/systemd/system"
BH_SELECTED_PROTO=""

mkdir -p "$CONF_DIR"
touch "$CONF_FILE"

# Format in tunnels.conf (Direct Plain GRE):
# ID|ROLE|IP_IRAN|IP_FOREIGN|PORTS|FWD_MODE (snat | realip)

# ───────── Common Helpers ─────────

sanitize() {
    local v="${1:-}"
    v="${v//$'\r'/}"
    v="${v//|/}"
    echo "${v// /}"
}

toml_escape() {
    local v="${1:-}"
    v="${v//\\/\\\\}"
    v="${v//\"/\\\"}"
    printf '%s' "$v"
}

shell_quote() {
    printf '%q' "${1:-}"
}

pause_enter() {
    echo ""
    read -r -p "  Press Enter for continue..." _
}

get_subnet() {
    local id="${1:-1}"
    [[ "$id" =~ ^[0-9]+$ ]] || id=1
    echo "10.214.${id}"
}

detect_public_ip() {
    local ip=""
    ip=$(curl -4 -fsS --max-time 3 https://api.ipify.org 2>/dev/null || true)
    if [[ -z "$ip" ]]; then
        ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
    fi
    echo "$ip"
}

valid_ports_spec() {
    local spec="${1// /}"
    [[ -z "$spec" || "$spec" == "all" || "$spec" == "ALL" || "$spec" == "-" ]] && return 1
    local arr item a b
    IFS=',' read -ra arr <<< "$spec"
    for item in "${arr[@]}"; do
        [[ -z "$item" ]] && return 1
        if [[ "$item" =~ ^[0-9]+$ ]]; then
            (( item >= 1 && item <= 65535 )) || return 1
        elif [[ "$item" =~ ^([0-9]+):([0-9]+)$ ]]; then
            a="${BASH_REMATCH[1]}"
            b="${BASH_REMATCH[2]}"
            (( a >= 1 && a <= 65535 && b >= 1 && b <= 65535 && a <= b )) || return 1
        else
            return 1
        fi
    done
    return 0
}

normalize_mode() {
    local m="${1:-}" extra="${2:-}"
    extra="${extra%%|*}"
    if [[ "$m" =~ ^[0-9]+$ && -n "$extra" ]]; then
        m="$extra"
    fi
    [[ "$m" == "realip" ]] && echo "realip" || echo "snat"
}

normalize_bool() {
    local v="${1:-false}"
    [ "$v" = "true" ] && echo "true" || echo "false"
}

section_header() {
    local title="$1" sub="${2:-}"
    echo ""
    echo -e "${MAGENTA}${BOLD}  ◈ ${title}${RESET}"
    [[ -n "$sub" ]] && echo -e "${DIM}    ${sub}${RESET}"
    echo -e "${DIM}  ──────────────────────────────────────────────────────${RESET}"
}

has_gre_tunnels() {
    grep -qvE '^[[:space:]]*(#|$)' "$CONF_FILE" 2>/dev/null
}

has_bh_tunnels() {
    local f
    [ -d "$BH_DIR" ] || return 1
    for f in "$BH_DIR"/iran*.toml "$BH_DIR"/kharej*.toml; do
        [ -f "$f" ] && return 0
    done
    return 1
}

show_banner() {
    local total=0 active=0 ir_cnt=0 fo_cnt=0 bh_total=0 bh_active=0 id role ip_ir ip_fo ports mode _extra f bn
    while IFS='|' read -r id role ip_ir ip_fo ports mode _extra; do
        [[ -z "$id" || "$id" == \#* ]] && continue
        total=$((total + 1))
        [[ "$role" == "iran" ]] && ir_cnt=$((ir_cnt + 1)) || fo_cnt=$((fo_cnt + 1))
        ip link show "neco-${id}" >/dev/null 2>&1 && active=$((active + 1))
    done < "$CONF_FILE"

    if [ -d "$BH_DIR" ]; then
        for f in "$BH_DIR"/iran*.toml "$BH_DIR"/kharej*.toml; do
            [ -f "$f" ] || continue
            bh_total=$((bh_total + 1))
            bn=$(basename "$f" .toml)
            if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "backhaul-${bn}.service"; then
                bh_active=$((bh_active + 1))
            fi
        done
    fi

    echo -e "${CYAN}${BOLD}"
    echo "  ╭──────────────────────────────────────────────────────╮"
    echo "  │  ⚡ NECO TUNNEL MANAGER  •  Direct + Reverse         │"
    echo "  │  ${DIM}Direct: Plain GRE   |   Reverse: All Backhaul${RESET}${CYAN}${BOLD}       │"
    echo "  ├──────────────────────────────────────────────────────┤"
    echo -e "  │  ${GREEN}● GRE: ${active}/${total}${RESET} ${DIM}(${CYAN}IR:${ir_cnt}${RESET} ${YELLOW}FO:${fo_cnt}${RESET}${DIM})${RESET} ${DIM}|${RESET} ${MAGENTA}BH: ${bh_active}/${bh_total}${RESET} ${DIM}|${RESET} ${BLUE}Auto-Boot: ON${RESET}${CYAN}${BOLD} │"
    echo "  ╰──────────────────────────────────────────────────────╯"
    echo -e "${RESET}"
}

save_tunnel_row() {
    local tid="$1" nrole="$2" nir="$3" nfo="$4" nports="$5" nmode="$6"
    local tmp found=0 raw_line
    tmp=$(mktemp) || return 1
    while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
        [[ -z "$raw_line" ]] && continue
        if [[ "$raw_line" == \#* ]]; then
            printf '%s\n' "$raw_line" >> "$tmp"
            continue
        fi
        if [[ "${raw_line%%|*}" == "$tid" ]]; then
            printf '%s|%s|%s|%s|%s|%s\n' "$tid" "$nrole" "$nir" "$nfo" "$nports" "$nmode" >> "$tmp"
            found=1
        else
            printf '%s\n' "$raw_line" >> "$tmp"
        fi
    done < "$CONF_FILE"
    if [[ "$found" == "0" ]]; then
        printf '%s|%s|%s|%s|%s|%s\n' "$tid" "$nrole" "$nir" "$nfo" "$nports" "$nmode" >> "$tmp"
    fi
    mv -f "$tmp" "$CONF_FILE" || { rm -f "$tmp"; return 1; }
}

del_rules_by_tag() {
    local tag="$1" mode="${2:-exact}" tbl chain line del_cmd
    for tbl in nat filter; do
        for chain in PREROUTING INPUT OUTPUT FORWARD POSTROUTING; do
            while IFS= read -r line; do
                [[ -z "$line" ]] && continue
                del_cmd="${line/-A /-D }"
                eval "iptables -t $tbl $del_cmd" 2>/dev/null || true
            done < <(
                if [[ "$mode" == "prefix" ]]; then
                    iptables -t "$tbl" -S "$chain" 2>/dev/null | grep -F "$tag" || true
                else
                    iptables -t "$tbl" -S "$chain" 2>/dev/null | grep -E "comment \"?${tag}(\"| |$)" || true
                fi
            )
        done
    done
}

# ───────── GRE Peer One-Line Command Generator ─────────

print_peer_setup_cmd() {
    local id="$1" local_role="$2" ip_ir="$3" ip_fo="$4" mode="$5" force_flag="${6:-0}"
    local subnet peer_role="foreign" peer_label="سرور خارج (${ip_fo})" extra_args=""
    subnet=$(get_subnet "$id")
    if [[ "$local_role" == "foreign" ]]; then
        peer_role="iran"
        peer_label="سرور ایران (${ip_ir})"
        extra_args=" --ports 443,8443"
    fi
    local f_arg=""
    [[ "$force_flag" == "1" ]] && f_arg=" --force"

    local cmd_full="bash <(curl -fsSL ${INSTALL_URL}) --quick --id ${id} --role ${peer_role} --iran ${ip_ir} --foreign ${ip_fo}${extra_args} --mode ${mode}${f_arg}"
    local cmd_local="neco-gre --quick --id ${id} --role ${peer_role} --iran ${ip_ir} --foreign ${ip_fo}${extra_args} --mode ${mode}${f_arg}"

    echo ""
    echo -e "  ${GREEN}${BOLD}╭─ 🚀 لینک نصب آسان و کانفیگ خودکار روی ${peer_label} ─────────${RESET}"
    echo -e "  ${GREEN}│${RESET}  ${BOLD}مشخصات تانل:${RESET} ID #${id}  ${DIM}|${RESET}  Local: ${CYAN}${subnet}.0/30${RESET} ${DIM}(IR: ${subnet}.2 ⇄ FO: ${subnet}.1)${RESET}  ${DIM}|${RESET}  Mode: ${YELLOW}${mode}${RESET}"
    echo -e "  ${GREEN}│${RESET}"
    echo -e "  ${GREEN}│${RESET}  ${BOLD}راهنما:${RESET}"
    echo -e "  ${GREEN}│${RESET}  1) وارد ترمینال ${peer_label} شو."
    echo -e "  ${GREEN}│${RESET}  2) دستور زرد زیر را کامل کپی و اجرا کن؛ خودش اسکریپت را نصب، تانل را ست و پینگ تست می‌گیرد:"
    echo -e "  ${GREEN}│${RESET}"
    echo -e "  ${YELLOW}${cmd_full}${RESET}"
    echo -e "  ${GREEN}│${RESET}"
    echo -e "  ${GREEN}│${RESET}  ${DIM}اگر neco-gre از قبل روی سرور مقابل نصب است، همین دستور کوتاه کافیست:${RESET}"
    echo -e "  ${CYAN}${cmd_local}${RESET}"
    if [[ "$peer_role" == "iran" ]]; then
        echo -e "  ${GREEN}│${RESET}  ${YELLOW}نکته:${RESET} در دستور بالا به جای ${BOLD}443,8443${RESET} پورت‌های دلخواه خودت را بگذار (مثال: 443 یا 2053,8443 یا 10000:20000)."
    fi
    echo -e "  ${GREEN}${BOLD}╰──────────────────────────────────────────────────────${RESET}"
}

# ───────── Core Direct Engine (Exact Raw Classic GRE) ─────────

stop_tunnel_runtime() {
    local id="$1"
    local dev="neco-${id}"
    local tbl=$((1000 + id)) prio

    del_rules_by_tag "neco-tun-${id}" "exact"
    ip link set "$dev" down 2>/dev/null || true
    ip tunnel del "$dev" 2>/dev/null || true

    ip rule show 2>/dev/null | awk -v t="lookup ${tbl}" 'index($0, t){gsub(":", "", $1); print $1}' | while read -r prio; do
        [[ -n "$prio" ]] && ip rule del priority "$prio" 2>/dev/null || true
    done
    ip route flush table "$tbl" 2>/dev/null || true
}

start_tunnel_runtime() {
    local id="$1" role="$2" ip_ir="$3" ip_fo="$4" ports="$5" mode="$6"
    local subnet dev ir_tun fo_tun tbl
    subnet=$(get_subnet "$id")
    dev="neco-${id}"
    ir_tun="${subnet}.2"
    fo_tun="${subnet}.1"
    tbl=$((1000 + id))

    stop_tunnel_runtime "$id"

    if [[ "$role" == "iran" ]]; then
        echo -e "${CYAN}  [*] Running config for IRAN server (${dev} • ${ir_tun}/30)...${RESET}"
        if ! ip tunnel add "$dev" mode gre local "$ip_ir" remote "$ip_fo" ttl 255; then
            echo -e "${RED}  ✗ خطا در ساخت ${dev}! بررسی کن تانل دیگری دقیقاً با همین IP مقصد (${ip_fo}) وجود نداشته باشد.${RESET}"
            return 1
        fi
        ip link set "$dev" up
        ip addr add "${ir_tun}/30" dev "$dev"
        sysctl -w net.ipv4.ip_forward=1 >/dev/null
    else
        echo -e "${CYAN}  [*] Running config for FOREIGN server (${dev} • ${fo_tun}/30)...${RESET}"
        if ! ip tunnel add "$dev" mode gre local "$ip_fo" remote "$ip_ir" ttl 255; then
            echo -e "${RED}  ✗ خطا در ساخت ${dev}! بررسی کن تانل دیگری دقیقاً با همین IP ایران (${ip_ir}) وجود نداشته باشد.${RESET}"
            return 1
        fi
        ip link set "$dev" up
        ip addr add "${fo_tun}/30" dev "$dev"
        iptables -C INPUT --proto icmp -j DROP 2>/dev/null || iptables -A INPUT --proto icmp -j DROP

        if [[ "$mode" == "realip" ]]; then
            sysctl -w net.ipv4.conf.all.rp_filter=2 >/dev/null 2>&1 || true
            sysctl -w "net.ipv4.conf.${dev}.rp_filter=2" >/dev/null 2>&1 || true
            ip route replace default via "$ir_tun" dev "$dev" table "$tbl"
            ip rule add from "$fo_tun" table "$tbl"
        fi
    fi
}

rebuild_nat() {
    del_rules_by_tag "neco-nat-" "prefix"

    local has_iran=0 has_foreign=0
    local id role ip_ir ip_fo ports mode _extra

    while IFS='|' read -r id role ip_ir ip_fo ports mode _extra; do
        [[ -z "$id" || "$id" == \#* ]] && continue
        if [[ "$role" == "iran" ]]; then
            has_iran=1
        else
            has_foreign=1
        fi
    done < "$CONF_FILE"

    if [[ "$has_foreign" == "0" ]]; then
        iptables -D INPUT --proto icmp -j DROP 2>/dev/null || true
    fi

    if [[ "$has_iran" == "1" ]]; then
        sysctl -w net.ipv4.ip_forward=1 >/dev/null

        # Manual port forwarding (TCP + UDP)
        while IFS='|' read -r id role ip_ir ip_fo ports mode _extra; do
            [[ -z "$id" || "$id" == \#* || "$role" != "iran" ]] && continue
            valid_ports_spec "$ports" || continue
            local fo_tun arr p
            fo_tun="$(get_subnet "$id").1"
            IFS=',' read -ra arr <<< "${ports// /}"
            for p in "${arr[@]}"; do
                [[ -z "$p" ]] && continue
                iptables -t nat -A PREROUTING -p tcp --dport "$p" -m comment --comment "neco-nat-dnat-${id}" -j DNAT --to-destination "$fo_tun"
                iptables -t nat -A PREROUTING -p udp --dport "$p" -m comment --comment "neco-nat-dnat-${id}" -j DNAT --to-destination "$fo_tun"
            done
        done < "$CONF_FILE"

        # SNAT per tunnel when mode=snat (Real-IP skips SNAT)
        while IFS='|' read -r id role ip_ir ip_fo ports mode _extra; do
            [[ -z "$id" || "$id" == \#* || "$role" != "iran" ]] && continue
            mode=$(normalize_mode "$mode" "${_extra:-}")
            if [[ "$mode" == "snat" ]]; then
                local ir_tun
                ir_tun="$(get_subnet "$id").2"
                iptables -t nat -A POSTROUTING -o "neco-${id}" -m comment --comment "neco-nat-snat-${id}" -j SNAT --to-source "$ir_tun"
            fi
        done < "$CONF_FILE"
    fi
}

apply_all() {
    local id role ip_ir ip_fo ports mode _extra ok=0
    while IFS='|' read -r id role ip_ir ip_fo ports mode _extra; do
        [[ -z "$id" || "$id" == \#* ]] && continue
        mode=$(normalize_mode "$mode" "${_extra:-}")
        start_tunnel_runtime "$id" "$role" "$ip_ir" "$ip_fo" "$ports" "$mode" && ok=$((ok + 1))
    done < "$CONF_FILE"
    rebuild_nat
    echo -e "${GREEN}${BOLD}  ✓ همه‌چیز اعمال شد (${ok} تانل GRE فعال).${RESET}"
}

setup_persistence() {
    if command -v systemctl >/dev/null 2>&1; then
        cat << EOT > "$SVC_FILE"
[Unit]
Description=NECO Multi-Tunnel Plain GRE Persistence
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$BIN_PATH --restore
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOT
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable neco-gre.service >/dev/null 2>&1 || true
    fi
}

# ───────── Quick Auto-Join CLI Mode (Direct GRE: --quick) ─────────

run_quick_mode() {
    local q_id="" q_role="" q_ir="" q_fo="" q_ports="" q_mode="snat" q_force=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --id)      q_id=$(sanitize "${2:-}"); shift 2 ;;
            --role)    q_role=$(sanitize "${2:-}"); shift 2 ;;
            --iran)    q_ir=$(sanitize "${2:-}"); shift 2 ;;
            --foreign) q_fo=$(sanitize "${2:-}"); shift 2 ;;
            --ports)   q_ports=$(sanitize "${2:-}"); shift 2 ;;
            --mode)    q_mode=$(sanitize "${2:-}"); shift 2 ;;
            --force)   q_force=1; shift ;;
            *) echo -e "${RED}Unknown argument: $1${RESET}"; exit 1 ;;
        esac
    done

    if ! [[ "$q_id" =~ ^[1-9][0-9]*$ ]] || (( q_id > 224 )); then
        echo -e "${RED}  ✗ Invalid --id (1-224).${RESET}"; exit 1
    fi
    if [[ "$q_role" != "iran" && "$q_role" != "foreign" ]]; then
        echo -e "${RED}  ✗ Invalid --role (iran|foreign).${RESET}"; exit 1
    fi
    if [[ -z "$q_ir" || -z "$q_fo" ]]; then
        echo -e "${RED}  ✗ Both --iran and --foreign IPs are required.${RESET}"; exit 1
    fi
    [[ "$q_mode" != "realip" ]] && q_mode="snat"

    if [[ "$q_role" == "iran" ]]; then
        if ! valid_ports_spec "$q_ports"; then
            echo -e "${RED}  ✗ برای سرور ایران وارد کردن پورت دستی با --ports الزامی است (مثال: --ports 443,8443).${RESET}"; exit 1
        fi
    else
        q_ports="-"
    fi

    if grep -q "^${q_id}|" "$CONF_FILE" && [[ "$q_force" == "0" ]]; then
        local ex_row ex_id ex_role ex_ir ex_fo ex_rest
        ex_row=$(grep "^${q_id}|" "$CONF_FILE" | head -n1)
        IFS='|' read -r ex_id ex_role ex_ir ex_fo ex_rest <<< "$ex_row"
        if [[ "$ex_ir" != "$q_ir" || "$ex_fo" != "$q_fo" ]]; then
            echo -e "${YELLOW}  [!] هشدار: تانل #${q_id} قبلاً با آی‌پی دیگری ثبت شده (${ex_ir} ⇄ ${ex_fo}).${RESET}"
            echo -e "${YELLOW}      اگر چند سرور ایران را به یک خارج وصل می‌کنی، روی سرور ایران جدید ID متفاوتی (مثلاً $((q_id + 1))) بساز.${RESET}"
            if [[ -r /dev/tty ]]; then
                local ans=""
                read -r -p "  می‌خواهی تانل #${q_id} را با اطلاعات جدید جایگزین کنی؟ [y/N]: " ans </dev/tty
                if [[ "$ans" != "y" && "$ans" != "Y" ]]; then
                    echo -e "${DIM}  لغو شد. هیچ تانلی تغییر نکرد.${RESET}"
                    exit 0
                fi
            else
                echo -e "${RED}  ✗ برای بازنویسی اجباری، پارامتر --force را اضافه کن.${RESET}"
                exit 1
            fi
        fi
    fi

    setup_persistence
    save_tunnel_row "$q_id" "$q_role" "$q_ir" "$q_fo" "$q_ports" "$q_mode"
    start_tunnel_runtime "$q_id" "$q_role" "$q_ir" "$q_fo" "$q_ports" "$q_mode" || exit 1
    rebuild_nat

    local subnet peer_tun
    subnet=$(get_subnet "$q_id")
    peer_tun="${subnet}.1"
    [[ "$q_role" == "foreign" ]] && peer_tun="${subnet}.2"

    echo ""
    echo -e "${GREEN}${BOLD}  ✓ تانل #${q_id} (${q_role^^} • neco-${q_id} • ${subnet}.0/30) با موفقیت نصب و راه‌اندازی شد!${RESET}"
    echo -e "${DIM}  [*] تست پینگ به سمت مقابل (${peer_tun})...${RESET}"
    if ping -c 3 -W 2 "$peer_tun"; then
        echo -e "\n${GREEN}${BOLD}  ✓ اتصال بین ایران و خارج کاملاً برقرار است!${RESET}"
    else
        echo -e "\n${YELLOW}  [!] تانل ساخته شد ولی پاسخ پینگ نیامد (اگر از ایران به خارج پینگ می‌گیری، به خاطر قانون DROP روی ICMP خارج طبیعی است؛ از سمت خارج به ایران تست کن).${RESET}"
    fi
    echo -e "${DIM}  برای مدیریت بعدی فقط دستور neco-gre را بزن.${RESET}"
    exit 0
}

# ───────── Reverse Engine: Backhaul (All 9 Protocols) ─────────

bh_install_pkg() {
    local pkg="$1"
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$pkg"
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q "$pkg"
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q "$pkg"
    else
        echo -e "${RED}  ✗ Package manager not supported. Install '${pkg}' manually.${RESET}"
        return 1
    fi
}

bh_install_deps() {
    local cmd
    for cmd in curl tar jq; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            echo -e "${YELLOW}  [*] Installing ${cmd}...${RESET}"
            bh_install_pkg "$cmd" || return 1
        fi
    done
    return 0
}

bh_download_core() {
    local mode="${1:-auto}"
    if [ "$mode" != "menu" ] && [ -f "${BH_DIR}/backhaul_premium" ]; then
        return 0
    fi

    if [ "$(uname)" != "Linux" ]; then
        echo -e "${RED}  ✗ Unsupported OS.${RESET}"
        return 1
    fi

    bh_install_deps || return 1

    local arch url tmp_dir extracted_bin
    arch=$(uname -m)
    case "$arch" in
        x86_64)        url="$BACKHAUL_AMD64_URL" ;;
        arm64|aarch64) url="$BACKHAUL_ARM64_URL" ;;
        *)
            echo -e "${RED}  ✗ Unsupported architecture: ${arch}.${RESET}"
            [ "$mode" = "menu" ] && pause_enter
            return 1
            ;;
    esac

    tmp_dir=$(mktemp -d)
    mkdir -p "$tmp_dir/extracted"

    echo -e "\n${CYAN}  [*] Downloading Backhaul Core from your source:${RESET}"
    echo -e "${YELLOW}      ${url}${RESET}\n"
    if ! curl -fsSL --retry 2 --connect-timeout 15 -o "$tmp_dir/backhaul.tar.gz" "$url"; then
        echo -e "${RED}  ✗ Download failed! Check that the .tar.gz file exists at the URL above.${RESET}"
        rm -rf "$tmp_dir"
        [ "$mode" = "menu" ] && pause_enter
        return 1
    fi

    echo -e "${CYAN}  [*] Extracting Backhaul Core...${RESET}"
    if ! tar -xzf "$tmp_dir/backhaul.tar.gz" -C "$tmp_dir/extracted"; then
        echo -e "${RED}  ✗ Archive extraction failed (invalid .tar.gz).${RESET}"
        rm -rf "$tmp_dir"
        [ "$mode" = "menu" ] && pause_enter
        return 1
    fi

    extracted_bin=""
    if [ -f "$tmp_dir/extracted/backhaul_premium" ]; then
        extracted_bin="$tmp_dir/extracted/backhaul_premium"
    elif [ -f "$tmp_dir/extracted/backhaul" ]; then
        extracted_bin="$tmp_dir/extracted/backhaul"
    else
        extracted_bin=$(find "$tmp_dir/extracted" -maxdepth 2 -type f \( -name 'backhaul_premium' -o -name 'backhaul' \) | head -n 1)
    fi

    if [ -z "$extracted_bin" ] || [ ! -f "$extracted_bin" ]; then
        echo -e "${RED}  ✗ Binary 'backhaul_premium' or 'backhaul' not found in archive.${RESET}"
        rm -rf "$tmp_dir"
        [ "$mode" = "menu" ] && pause_enter
        return 1
    fi

    mkdir -p "$BH_DIR"
    mv -f "$extracted_bin" "${BH_DIR}/backhaul_premium"
    chmod u+x "${BH_DIR}/backhaul_premium"
    rm -rf "$tmp_dir"
    rm -f "${BH_DIR}/LICENSE" "${BH_DIR}/README.md" >/dev/null 2>&1 || true

    echo -e "${GREEN}  ✓ Backhaul Core installed successfully.${RESET}"
    if [ "$mode" = "menu" ]; then
        echo -e "${CYAN}  نکته: پس از آپدیت هسته، سرویس‌های فعال Backhaul را ری‌استارت کن.${RESET}"
        pause_enter
    fi
    return 0
}

bh_valid_transport() {
    [[ "${1:-}" =~ ^(tcp|tcpmux|utcpmux|ws|wsmux|uwsmux|udp|tcptun|faketcptun)$ ]]
}

bh_check_port() {
    local port="$1" proto="${2:-tcp}"
    [ -z "$port" ] && return 1
    if [ "$proto" = "udp" ]; then
        ss -ulnH "sport = :${port}" 2>/dev/null | grep -qE ":${port}\b"
    else
        ss -tlnH "sport = :${port}" 2>/dev/null | grep -qE ":${port}\b"
    fi
}

bh_valid_port_rule() {
    local port="$1"
    [[ "$port" =~ ^[0-9]+-[0-9]+$ ]] \
        || [[ "$port" =~ ^[0-9]+-[0-9]+:[0-9]+$ ]] \
        || [[ "$port" =~ ^[0-9]+-[0-9]+=([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+):[0-9]+$ ]] \
        || [[ "$port" =~ ^[0-9]+$ ]] \
        || [[ "$port" =~ ^[0-9]+=[0-9]+$ ]] \
        || [[ "$port" =~ ^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+):[0-9]+=[0-9]+$ ]] \
        || [[ "$port" =~ ^[0-9]+=[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$ ]] \
        || [[ "$port" =~ ^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+):[0-9]+=[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$ ]]
}

bh_valid_subnet() {
    local s="$1" ip mask a b c d
    [[ "$s" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]] || return 1
    IFS='/' read -r ip mask <<< "$s"
    (( mask >= 1 && mask <= 32 )) || return 1
    IFS='.' read -r a b c d <<< "$ip"
    (( a <= 255 && b <= 255 && c <= 255 && d <= 255 ))
}

bh_select_protocol() {
    BH_SELECTED_PROTO=""
    section_header "Reverse Tunnel • Backhaul Protocols" "انتخاب پروتکل تانل معکوس (Backhaul Core از گیت‌هاب شما)"
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}tcp${RESET}         ${DIM}• TCP معکوس (پشتیبانی از Accept UDP و IP Limit)${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}tcpmux${RESET}      ${DIM}• مالتی‌پلکس روی TCP (Mux Concurrency و Version)${RESET}"
    echo -e "   ${CYAN}${BOLD}3${RESET} ▸ ${BOLD}utcpmux${RESET}     ${DIM}• نسخه uTCPMux (Mux Version)${RESET}"
    echo -e "   ${GREEN}${BOLD}4${RESET} ▸ ${BOLD}ws${RESET}          ${DIM}• WebSocket (پشتیبانی از Edge IP / Domain)${RESET}"
    echo -e "   ${GREEN}${BOLD}5${RESET} ▸ ${BOLD}wsmux${RESET}       ${DIM}• WebSocket Mux (Edge IP و Mux Concurrency)${RESET}"
    echo -e "   ${GREEN}${BOLD}6${RESET} ▸ ${BOLD}uwsmux${RESET}      ${DIM}• uWS Mux (Edge IP و Mux Version)${RESET}"
    echo -e "   ${YELLOW}${BOLD}7${RESET} ▸ ${BOLD}udp${RESET}         ${DIM}• تانل معکوس UDP${RESET}"
    echo -e "   ${MAGENTA}${BOLD}8${RESET} ▸ ${BOLD}tcptun${RESET}      ${DIM}• لایه ۳ / TUN روی TCP (TUN Name, Subnet, MTU)${RESET}"
    echo -e "   ${MAGENTA}${BOLD}9${RESET} ▸ ${BOLD}faketcptun${RESET}  ${DIM}• لایه ۳ / TUN با FakeTCP (TUN Name, Subnet, MTU)${RESET}"
    echo -e "   ${DIM}${BOLD}0${RESET} ▸ ${DIM}Back${RESET}"
    echo ""
    local pchoice
    read -r -p "  Select protocol [0-9]: " pchoice
    case "$pchoice" in
        1) BH_SELECTED_PROTO="tcp" ;;
        2) BH_SELECTED_PROTO="tcpmux" ;;
        3) BH_SELECTED_PROTO="utcpmux" ;;
        4) BH_SELECTED_PROTO="ws" ;;
        5) BH_SELECTED_PROTO="wsmux" ;;
        6) BH_SELECTED_PROTO="uwsmux" ;;
        7) BH_SELECTED_PROTO="udp" ;;
        8) BH_SELECTED_PROTO="tcptun" ;;
        9) BH_SELECTED_PROTO="faketcptun" ;;
        0) return 1 ;;
        *) echo -e "${RED}  ✗ گزینه نامعتبر.${RESET}"; sleep 1; return 1 ;;
    esac
    return 0
}

bh_print_peer_cmd() {
    local local_role="$1" ir_ip="$2" port="$3" transport="$4" token="$5" nodelay="$6" mux_ver="$7" tun_name="$8" tun_subnet="$9" mtu="${10}"
    local peer_role="kharej" peer_label="سرور خارج" extra=""
    if [ "$local_role" = "kharej" ]; then
        peer_role="iran"
        peer_label="سرور ایران"
        if [[ "$transport" != "tcptun" && "$transport" != "faketcptun" ]]; then
            extra=" --ports 443,8443"
        fi
    fi

    local q_ir q_tok q_tun q_sub
    q_ir=$(shell_quote "$ir_ip")
    q_tok=$(shell_quote "$token")
    q_tun=$(shell_quote "$tun_name")
    q_sub=$(shell_quote "$tun_subnet")

    local tun_args=""
    if [[ "$transport" == "tcptun" || "$transport" == "faketcptun" ]]; then
        tun_args=" --tun-name ${q_tun} --tun-subnet ${q_sub} --mtu ${mtu}"
    fi
    local mux_args=""
    if [[ "$transport" =~ ^(tcpmux|wsmux|utcpmux|uwsmux)$ ]]; then
        mux_args=" --mux-ver ${mux_ver}"
    fi

    local cmd="bash <(curl -fsSL ${INSTALL_URL}) --bh-quick --role ${peer_role} --iran ${q_ir} --port ${port} --transport ${transport} --token ${q_tok} --nodelay ${nodelay}${mux_args}${tun_args}${extra}"

    echo ""
    echo -e "  ${GREEN}${BOLD}╭─ 🚀 لینک نصب آسان Backhaul روی ${peer_label} ────────────────${RESET}"
    echo -e "  ${GREEN}│${RESET}  ${BOLD}مشخصات:${RESET} Transport: ${CYAN}${transport}${RESET} ${DIM}|${RESET} Port: ${YELLOW}${port}${RESET} ${DIM}|${RESET} Token: ${YELLOW}${token}${RESET}"
    if [[ "$transport" == "tcptun" || "$transport" == "faketcptun" ]]; then
        echo -e "  ${GREEN}│${RESET}  ${BOLD}TUN:${RESET} ${tun_name} ${DIM}|${RESET} Subnet: ${tun_subnet} ${DIM}|${RESET} MTU: ${mtu}"
    fi
    echo -e "  ${GREEN}│${RESET}"
    echo -e "  ${GREEN}│${RESET}  ${BOLD}دستور تک‌خطی برای ${peer_label}:${RESET}"
    echo -e "  ${YELLOW}${cmd}${RESET}"
    if [ "$peer_role" = "iran" ] && [[ "$transport" != "tcptun" && "$transport" != "faketcptun" ]]; then
        echo -e "  ${GREEN}│${RESET}  ${DIM}نکته: در دستور بالا پورت‌های بعد از --ports را مطابق نیازت تغییر بده.${RESET}"
    fi
    echo -e "  ${GREEN}${BOLD}╰──────────────────────────────────────────────────────${RESET}"
}

bh_write_iran_conf() {
    local tunnel_port="$1" transport="$2" accept_udp="$3" token="$4" nodelay="$5" channel_size="$6" heartbeat="$7" mux="$8" mux_version="$9" sniffer="${10}" web_port="${11}" proxy_protocol="${12}" tun_name="${13}" tun_subnet="${14}" mtu="${15}" input_ports="${16}"
    local esc_tok esc_tun esc_sub p
    esc_tok=$(toml_escape "$token")
    esc_tun=$(toml_escape "$tun_name")
    esc_sub=$(toml_escape "$tun_subnet")

    mkdir -p "$BH_DIR"
    cat << EOF > "${BH_DIR}/iran${tunnel_port}.toml"
[server]
bind_addr = ":${tunnel_port}"
transport = "${transport}"
accept_udp = ${accept_udp}
token = "${esc_tok}"
keepalive_period = 75
nodelay = ${nodelay}
channel_size = ${channel_size}
heartbeat = ${heartbeat}
mux_con = ${mux}
mux_version = ${mux_version}
mux_framesize = 32768
mux_recievebuffer = 4194304
mux_streambuffer = 2000000
sniffer = ${sniffer}
web_port = ${web_port}
sniffer_log = "/root/log.json"
log_level = "info"
proxy_protocol = ${proxy_protocol}
tun_name = "${esc_tun}"
tun_subnet = "${esc_sub}"
mtu = ${mtu}

ports = [
EOF

    if [[ "$transport" != "tcptun" && "$transport" != "faketcptun" && -n "$input_ports" ]]; then
        local -a arr=()
        IFS=',' read -r -a arr <<< "${input_ports// /}"
        for p in "${arr[@]}"; do
            [ -z "$p" ] && continue
            if bh_valid_port_rule "$p"; then
                echo "    \"${p}\"," >> "${BH_DIR}/iran${tunnel_port}.toml"
            else
                echo -e "${RED}  [ERROR] Invalid port mapping: ${p}. Skipping.${RESET}"
            fi
        done
    fi
    echo "]" >> "${BH_DIR}/iran${tunnel_port}.toml"

    cat << EOF > "${SERVICE_DIR}/backhaul-iran${tunnel_port}.service"
[Unit]
Description=Backhaul Iran Port ${tunnel_port} (${transport})
After=network.target

[Service]
Type=simple
ExecStart=${BH_DIR}/backhaul_premium -c ${BH_DIR}/iran${tunnel_port}.toml
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload >/dev/null 2>&1
    systemctl enable --now "backhaul-iran${tunnel_port}.service" >/dev/null 2>&1
}

bh_write_kharej_conf() {
    local server_addr="$1" tunnel_port="$2" edge_raw="$3" transport="$4" token="$5" pool="$6" nodelay="$7" mux_version="$8" sniffer="$9" web_port="${10}" ip_limit="${11}" tun_name="${12}" tun_subnet="${13}" mtu="${14}"
    local remote_addr edge_line esc_tok esc_tun esc_sub esc_edge
    if [[ "$server_addr" == *:* && "$server_addr" != \[*\] ]]; then
        remote_addr="[${server_addr}]:${tunnel_port}"
    else
        remote_addr="${server_addr}:${tunnel_port}"
    fi
    if [ -n "$edge_raw" ]; then
        esc_edge=$(toml_escape "$edge_raw")
        edge_line="edge_ip = \"${esc_edge}\""
    else
        edge_line="#edge_ip = \"188.114.96.0\""
    fi
    esc_tok=$(toml_escape "$token")
    esc_tun=$(toml_escape "$tun_name")
    esc_sub=$(toml_escape "$tun_subnet")

    mkdir -p "$BH_DIR"
    cat << EOF > "${BH_DIR}/kharej${tunnel_port}.toml"
[client]
remote_addr = "${remote_addr}"
${edge_line}
transport = "${transport}"
token = "${esc_tok}"
connection_pool = ${pool}
aggressive_pool = false
keepalive_period = 75
nodelay = ${nodelay}
retry_interval = 3
dial_timeout = 10
mux_version = ${mux_version}
mux_framesize = 32768
mux_recievebuffer = 4194304
mux_streambuffer = 2000000
sniffer = ${sniffer}
web_port = ${web_port}
sniffer_log = "/root/log.json"
log_level = "info"
ip_limit = ${ip_limit}
tun_name = "${esc_tun}"
tun_subnet = "${esc_sub}"
mtu = ${mtu}
EOF

    cat << EOF > "${SERVICE_DIR}/backhaul-kharej${tunnel_port}.service"
[Unit]
Description=Backhaul Kharej Port ${tunnel_port} (${transport})
After=network.target

[Service]
Type=simple
ExecStart=${BH_DIR}/backhaul_premium -c ${BH_DIR}/kharej${tunnel_port}.toml
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload >/dev/null 2>&1
    systemctl enable --now "backhaul-kharej${tunnel_port}.service" >/dev/null 2>&1
}

bh_iran_config() {
    local transport="$1"
    local proto_check="tcp"
    [ "$transport" = "udp" ] && proto_check="udp"

    section_header "Backhaul IRAN Server" "Transport: ${transport}"

    local tunnel_port=""
    while true; do
        read -r -p "  [*] Tunnel port [23-65535]: " tunnel_port
        tunnel_port=$(sanitize "$tunnel_port")
        if [[ "$tunnel_port" =~ ^[0-9]+$ ]] && (( tunnel_port > 22 && tunnel_port <= 65535 )); then
            if bh_check_port "$tunnel_port" "$proto_check"; then
                echo -e "${RED}  ✗ Port ${tunnel_port} (${proto_check^^}) is already in use.${RESET}"
            else
                break
            fi
        else
            echo -e "${RED}  ✗ Enter a valid port between 23 and 65535.${RESET}"
        fi
    done

    local tun_name="backhaul" tun_subnet="10.10.10.0/24" mtu="1500"
    if [[ "$transport" == "tcptun" || "$transport" == "faketcptun" ]]; then
        while true; do
            read -r -p "  [-] TUN Device Name [default: backhaul]: " tun_name
            tun_name="${tun_name:-backhaul}"
            [[ "$tun_name" =~ ^[a-zA-Z0-9]+$ ]] && break
            echo -e "${RED}  ✗ Invalid TUN device name.${RESET}"
        done
        while true; do
            read -r -p "  [-] TUN Subnet [default: 10.10.10.0/24]: " tun_subnet
            tun_subnet="${tun_subnet:-10.10.10.0/24}"
            bh_valid_subnet "$tun_subnet" && break
            echo -e "${RED}  ✗ Enter valid CIDR subnet (e.g. 10.10.10.0/24).${RESET}"
        done
        while true; do
            read -r -p "  [-] TUN MTU [576-9000, default: 1500]: " mtu
            mtu="${mtu:-1500}"
            [[ "$mtu" =~ ^[0-9]+$ ]] && (( mtu >= 576 && mtu <= 9000 )) && break
            echo -e "${RED}  ✗ Enter valid MTU (576-9000).${RESET}"
        done
    fi

    local accept_udp="false"
    if [ "$transport" = "tcp" ]; then
        accept_udp=""
        while [[ "$accept_udp" != "true" && "$accept_udp" != "false" ]]; do
            read -r -p "  [-] Accept UDP over TCP (true/false) [default: false]: " accept_udp
            accept_udp="${accept_udp:-false}"
        done
    fi

    local channel_size="2048"
    if [[ "$transport" != "tcptun" && "$transport" != "faketcptun" ]]; then
        while true; do
            read -r -p "  [-] Channel Size [65-8192, default: 2048]: " channel_size
            channel_size="${channel_size:-2048}"
            [[ "$channel_size" =~ ^[0-9]+$ ]] && (( channel_size > 64 && channel_size <= 8192 )) && break
            echo -e "${RED}  ✗ Invalid channel size (65-8192).${RESET}"
        done
    fi

    local nodelay="false"
    if [ "$transport" != "udp" ]; then
        nodelay=""
        while [[ "$nodelay" != "true" && "$nodelay" != "false" ]]; do
            read -r -p "  [-] Enable TCP_NODELAY (true/false) [default: true]: " nodelay
            nodelay="${nodelay:-true}"
        done
    fi

    local heartbeat="40"
    if [[ "$transport" != "tcptun" && "$transport" != "faketcptun" ]]; then
        while true; do
            read -r -p "  [-] Heartbeat seconds [2-240, default: 40]: " heartbeat
            heartbeat="${heartbeat:-40}"
            [[ "$heartbeat" =~ ^[0-9]+$ ]] && (( heartbeat > 1 && heartbeat <= 240 )) && break
            echo -e "${RED}  ✗ Invalid heartbeat (2-240).${RESET}"
        done
    fi

    local token=""
    read -r -p "  [-] Security Token [default: your_token]: " token
    token="${token:-your_token}"

    local mux="8"
    if [[ "$transport" =~ ^(tcpmux|wsmux)$ ]]; then
        while true; do
            read -r -p "  [-] Mux Concurrency [1-1000, default: 8]: " mux
            mux="${mux:-8}"
            [[ "$mux" =~ ^[0-9]+$ ]] && (( mux > 0 && mux <= 1000 )) && break
            echo -e "${RED}  ✗ Invalid mux concurrency (1-1000).${RESET}"
        done
    fi

    local mux_version="2"
    if [[ "$transport" =~ ^(tcpmux|wsmux|utcpmux|uwsmux)$ ]]; then
        while true; do
            read -r -p "  [-] Mux Version (1 or 2) [default: 2]: " mux_version
            mux_version="${mux_version:-2}"
            [[ "$mux_version" == "1" || "$mux_version" == "2" ]] && break
            echo -e "${RED}  ✗ Enter 1 or 2.${RESET}"
        done
    fi

    local sniffer=""
    while [[ "$sniffer" != "true" && "$sniffer" != "false" ]]; do
        read -r -p "  [-] Enable Sniffer (true/false) [default: false]: " sniffer
        sniffer="${sniffer:-false}"
    done

    local web_port=""
    while true; do
        read -r -p "  [-] Web Port (0 to disable) [default: 0]: " web_port
        web_port="${web_port:-0}"
        if [ "$web_port" = "0" ]; then
            break
        elif [[ "$web_port" =~ ^[0-9]+$ ]] && (( web_port >= 23 && web_port <= 65535 )); then
            if bh_check_port "$web_port" "tcp"; then
                echo -e "${RED}  ✗ Port ${web_port} is already in use.${RESET}"
            else
                break
            fi
        else
            echo -e "${RED}  ✗ Invalid port (23-65535 or 0).${RESET}"
        fi
    done

    local proxy_protocol="false"
    if [[ ! "$transport" =~ ^(ws|udp|tcptun|faketcptun)$ ]]; then
        proxy_protocol=""
        while [[ "$proxy_protocol" != "true" && "$proxy_protocol" != "false" ]]; do
            read -r -p "  [-] Enable Proxy Protocol (true/false) [default: false]: " proxy_protocol
            proxy_protocol="${proxy_protocol:-false}"
        done
    fi

    local input_ports=""
    if [[ "$transport" != "tcptun" && "$transport" != "faketcptun" ]]; then
        echo ""
        echo -e "  ${GREEN}${BOLD}[*] Supported Port Formats:${RESET}"
        echo "    1. 443-600                  (range)"
        echo "    2. 443-600:5201             (range -> single port)"
        echo "    3. 443-600=1.1.1.1:5201     (range -> ip:port)"
        echo "    4. 443                      (single port)"
        echo "    5. 4000=5000                (local -> remote port)"
        echo "    6. 127.0.0.2:443=5201       (bind ip:port -> port)"
        echo "    7. 443=1.1.1.1:5201         (port -> ip:port)"
        echo "    8. 127.0.0.2:443=1.1.1.1:5201"
        echo ""
        read -r -p "  [*] Enter ports (comma-separated): " input_ports
        input_ports="${input_ports// /}"
    fi

    if bh_write_iran_conf "$tunnel_port" "$transport" "$accept_udp" "$token" "$nodelay" "$channel_size" "$heartbeat" "$mux" "$mux_version" "$sniffer" "$web_port" "$proxy_protocol" "$tun_name" "$tun_subnet" "$mtu" "$input_ports"; then
        echo -e "\n${GREEN}${BOLD}  ✓ Backhaul IRAN service (backhaul-iran${tunnel_port}.service • ${transport}) started!${RESET}"
        local my_ip
        my_ip=$(detect_public_ip)
        [ -z "$my_ip" ] && my_ip="IRAN_IP"
        bh_print_peer_cmd "iran" "$my_ip" "$tunnel_port" "$transport" "$token" "$nodelay" "$mux_version" "$tun_name" "$tun_subnet" "$mtu"
    else
        echo -e "\n${RED}  ✗ Failed to start backhaul-iran${tunnel_port}.service. Check logs in option 8.${RESET}"
    fi
    pause_enter
}

bh_kharej_config() {
    local transport="$1"
    section_header "Backhaul FOREIGN (Kharej) Server" "Transport: ${transport}"

    local server_addr=""
    while [ -z "$server_addr" ]; do
        read -r -p "  [*] IRAN server IP address [IPv4/IPv6]: " server_addr
        server_addr=$(sanitize "$server_addr")
    done

    local tunnel_port=""
    while true; do
        read -r -p "  [*] Tunnel port [23-65535]: " tunnel_port
        tunnel_port=$(sanitize "$tunnel_port")
        [[ "$tunnel_port" =~ ^[0-9]+$ ]] && (( tunnel_port > 22 && tunnel_port <= 65535 )) && break
        echo -e "${RED}  ✗ Enter a valid port between 23 and 65535.${RESET}"
    done

    local tun_name="backhaul" tun_subnet="10.10.10.0/24" mtu="1500"
    if [[ "$transport" == "tcptun" || "$transport" == "faketcptun" ]]; then
        while true; do
            read -r -p "  [-] TUN Device Name [default: backhaul]: " tun_name
            tun_name="${tun_name:-backhaul}"
            [[ "$tun_name" =~ ^[a-zA-Z0-9]+$ ]] && break
            echo -e "${RED}  ✗ Invalid TUN device name.${RESET}"
        done
        while true; do
            read -r -p "  [-] TUN Subnet [default: 10.10.10.0/24]: " tun_subnet
            tun_subnet="${tun_subnet:-10.10.10.0/24}"
            bh_valid_subnet "$tun_subnet" && break
            echo -e "${RED}  ✗ Enter valid CIDR subnet (e.g. 10.10.10.0/24).${RESET}"
        done
        while true; do
            read -r -p "  [-] TUN MTU [576-9000, default: 1500]: " mtu
            mtu="${mtu:-1500}"
            [[ "$mtu" =~ ^[0-9]+$ ]] && (( mtu >= 576 && mtu <= 9000 )) && break
            echo -e "${RED}  ✗ Enter valid MTU (576-9000).${RESET}"
        done
    fi

    local edge_raw=""
    if [[ "$transport" =~ ^(ws|wsmux|uwsmux)$ ]]; then
        read -r -p "  [-] Edge IP/Domain (optional, Enter to disable): " edge_raw
    fi

    local token=""
    read -r -p "  [-] Security Token [default: your_token]: " token
    token="${token:-your_token}"

    local nodelay="false"
    if [ "$transport" != "udp" ]; then
        nodelay=""
        while [[ "$nodelay" != "true" && "$nodelay" != "false" ]]; do
            read -r -p "  [-] Enable TCP_NODELAY (true/false) [default: true]: " nodelay
            nodelay="${nodelay:-true}"
        done
    fi

    local pool="8"
    if [[ "$transport" != "tcptun" && "$transport" != "faketcptun" ]]; then
        while true; do
            read -r -p "  [-] Connection Pool [2-1024, default: 8]: " pool
            pool="${pool:-8}"
            [[ "$pool" =~ ^[0-9]+$ ]] && (( pool > 1 && pool <= 1024 )) && break
            echo -e "${RED}  ✗ Invalid pool (2-1024).${RESET}"
        done
    fi

    local mux_version="2"
    if [[ "$transport" =~ ^(tcpmux|wsmux|utcpmux|uwsmux)$ ]]; then
        while true; do
            read -r -p "  [-] Mux Version (1 or 2) [default: 2]: " mux_version
            mux_version="${mux_version:-2}"
            [[ "$mux_version" == "1" || "$mux_version" == "2" ]] && break
            echo -e "${RED}  ✗ Enter 1 or 2.${RESET}"
        done
    fi

    local sniffer=""
    while [[ "$sniffer" != "true" && "$sniffer" != "false" ]]; do
        read -r -p "  [-] Enable Sniffer (true/false) [default: false]: " sniffer
        sniffer="${sniffer:-false}"
    done

    local web_port=""
    while true; do
        read -r -p "  [-] Web Port (0 to disable) [default: 0]: " web_port
        web_port="${web_port:-0}"
        if [ "$web_port" = "0" ]; then
            break
        elif [[ "$web_port" =~ ^[0-9]+$ ]] && (( web_port >= 23 && web_port <= 65535 )); then
            if bh_check_port "$web_port" "tcp"; then
                echo -e "${RED}  ✗ Port ${web_port} is already in use.${RESET}"
            else
                break
            fi
        else
            echo -e "${RED}  ✗ Invalid port (23-65535 or 0).${RESET}"
        fi
    done

    local ip_limit="false"
    if [[ ! "$transport" =~ ^(ws|udp|tcptun|faketcptun)$ ]]; then
        ip_limit=""
        while [[ "$ip_limit" != "true" && "$ip_limit" != "false" ]]; do
            read -r -p "  [-] Enable IP Limit for X-UI Panel (true/false) [default: false]: " ip_limit
            ip_limit="${ip_limit:-false}"
        done
    fi

    if bh_write_kharej_conf "$server_addr" "$tunnel_port" "$edge_raw" "$transport" "$token" "$pool" "$nodelay" "$mux_version" "$sniffer" "$web_port" "$ip_limit" "$tun_name" "$tun_subnet" "$mtu"; then
        echo -e "\n${GREEN}${BOLD}  ✓ Backhaul KHAREJ service (backhaul-kharej${tunnel_port}.service • ${transport}) started!${RESET}"
        bh_print_peer_cmd "kharej" "$server_addr" "$tunnel_port" "$transport" "$token" "$nodelay" "$mux_version" "$tun_name" "$tun_subnet" "$mtu"
    else
        echo -e "\n${RED}  ✗ Failed to start backhaul-kharej${tunnel_port}.service. Check logs in option 8.${RESET}"
    fi
    pause_enter
}

bh_configure_tunnel() {
    bh_download_core "init" || { pause_enter; return 1; }
    bh_select_protocol || return 0
    local transport="$BH_SELECTED_PROTO"

    echo ""
    echo -e "  ${BOLD}موقعیت این سرور (Server Location • ${CYAN}${transport}${RESET}${BOLD}):${RESET}"
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}IRAN${RESET}    ${DIM}(سرور ایران)${RESET}"
    echo -e "   ${YELLOW}${BOLD}2${RESET} ▸ ${BOLD}FOREIGN${RESET} ${DIM}(سرور خارج / Kharej)${RESET}"
    echo -e "   ${DIM}${BOLD}0${RESET} ▸ ${DIM}Back${RESET}"
    read -r -p "  Select [0-2]: " loc
    case "$loc" in
        1) bh_iran_config "$transport" ;;
        2) bh_kharej_config "$transport" ;;
        *) return ;;
    esac
}

bh_quick_mode() {
    local role="" ir_ip="" port="" transport="" token="your_token"
    local accept_udp="false" nodelay="" channel_size="2048" heartbeat="40" mux_con="8" mux_ver="2"
    local sniffer="false" web_port="0" proxy_protocol="false" ip_limit="false" pool="8" edge_ip=""
    local tun_name="backhaul" tun_subnet="10.10.10.0/24" mtu="1500" ports=""

    while [ $# -gt 0 ]; do
        case "$1" in
            --role)           role=$(sanitize "${2:-}"); shift 2 ;;
            --iran)           ir_ip=$(sanitize "${2:-}"); shift 2 ;;
            --port)           port=$(sanitize "${2:-}"); shift 2 ;;
            --transport)      transport=$(sanitize "${2:-}"); shift 2 ;;
            --token)          token="${2:-your_token}"; shift 2 ;;
            --accept-udp)     accept_udp=$(normalize_bool "${2:-false}"); shift 2 ;;
            --nodelay)        nodelay=$(normalize_bool "${2:-true}"); shift 2 ;;
            --channel-size)   channel_size=$(sanitize "${2:-2048}"); shift 2 ;;
            --heartbeat)      heartbeat=$(sanitize "${2:-40}"); shift 2 ;;
            --mux-con)        mux_con=$(sanitize "${2:-8}"); shift 2 ;;
            --mux-ver)        mux_ver=$(sanitize "${2:-2}"); shift 2 ;;
            --sniffer)        sniffer=$(normalize_bool "${2:-false}"); shift 2 ;;
            --web-port)       web_port=$(sanitize "${2:-0}"); shift 2 ;;
            --proxy-protocol) proxy_protocol=$(normalize_bool "${2:-false}"); shift 2 ;;
            --ip-limit)       ip_limit=$(normalize_bool "${2:-false}"); shift 2 ;;
            --pool)           pool=$(sanitize "${2:-8}"); shift 2 ;;
            --edge-ip)        edge_ip="${2:-}"; shift 2 ;;
            --tun-name)       tun_name="${2:-backhaul}"; shift 2 ;;
            --tun-subnet)     tun_subnet="${2:-10.10.10.0/24}"; shift 2 ;;
            --mtu)            mtu=$(sanitize "${2:-1500}"); shift 2 ;;
            --ports)          ports=$(sanitize "${2:-}"); shift 2 ;;
            *) echo -e "${RED}Unknown argument: $1${RESET}"; exit 1 ;;
        esac
    done

    [ "$role" = "foreign" ] && role="kharej"
    if [ "$role" != "iran" ] && [ "$role" != "kharej" ]; then
        echo -e "${RED}  ✗ Invalid --role (iran|kharej).${RESET}"; exit 1
    fi
    if ! [[ "$port" =~ ^[0-9]+$ ]] || (( port <= 22 || port > 65535 )); then
        echo -e "${RED}  ✗ Invalid --port (23-65535).${RESET}"; exit 1
    fi
    if ! bh_valid_transport "$transport"; then
        echo -e "${RED}  ✗ Invalid --transport.${RESET}"; exit 1
    fi
    if [ -z "$nodelay" ]; then
        [ "$transport" = "udp" ] && nodelay="false" || nodelay="true"
    fi
    [ "$transport" = "udp" ] && nodelay="false"

    bh_download_core "init" || exit 1

    if [ "$role" = "iran" ]; then
        if bh_write_iran_conf "$port" "$transport" "$accept_udp" "$token" "$nodelay" "$channel_size" "$heartbeat" "$mux_con" "$mux_ver" "$sniffer" "$web_port" "$proxy_protocol" "$tun_name" "$tun_subnet" "$mtu" "$ports"; then
            echo -e "${GREEN}${BOLD}  ✓ Backhaul IRAN service (backhaul-iran${port}.service • ${transport}) started!${RESET}"
        else
            echo -e "${RED}  ✗ Failed to start backhaul-iran${port}.service.${RESET}"; exit 1
        fi
    else
        [ -z "$ir_ip" ] && { echo -e "${RED}  ✗ --iran IP required for kharej role.${RESET}"; exit 1; }
        if bh_write_kharej_conf "$ir_ip" "$port" "$edge_ip" "$transport" "$token" "$pool" "$nodelay" "$mux_ver" "$sniffer" "$web_port" "$ip_limit" "$tun_name" "$tun_subnet" "$mtu"; then
            echo -e "${GREEN}${BOLD}  ✓ Backhaul KHAREJ service (backhaul-kharej${port}.service • ${transport}) started!${RESET}"
        else
            echo -e "${RED}  ✗ Failed to start backhaul-kharej${port}.service.${RESET}"; exit 1
        fi
    fi
    exit 0
}

bh_list_tunnels() {
    if ! has_bh_tunnels; then
        echo -e "${YELLOW}  [!] هیچ تانل Backhaul (Reverse) ثبت نشده است.${RESET}"
        return 1
    fi

    local f bn role_label port tr addr pts st
    for f in "$BH_DIR"/iran*.toml "$BH_DIR"/kharej*.toml; do
        [ -f "$f" ] || continue
        bn=$(basename "$f" .toml)
        if [[ "$bn" == iran* ]]; then
            role_label="IRAN"
            port="${bn#iran}"
            addr=$(awk -F'=' '/^[[:space:]]*bind_addr[[:space:]]*=/{gsub(/["[:space:]]/, "", $2); print $2; exit}' "$f")
            pts=$(awk '/^[[:space:]]*ports[[:space:]]*=[[:space:]]*\[/{flag=1; next} /^\]/{flag=0} flag{gsub(/[",[:space:]]/, ""); if(length($0)) out=(out?out",":"")$0} END{print (out?out:"-")}' "$f")
        else
            role_label="FOREIGN"
            port="${bn#kharej}"
            addr=$(awk -F'=' '/^[[:space:]]*remote_addr[[:space:]]*=/{gsub(/["[:space:]]/, "", $2); print $2; exit}' "$f")
            pts="-"
        fi
        tr=$(awk -F'=' '/^[[:space:]]*transport[[:space:]]*=/{gsub(/["[:space:]]/, "", $2); print $2; exit}' "$f")
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "backhaul-${bn}.service"; then
            st="${GREEN}● UP${RESET}"
        else
            st="${RED}○ DOWN${RESET}"
        fi
        echo -e "  ${MAGENTA}╭─${RESET} ${BOLD}Backhaul #${port}${RESET} ${DIM}(${bn})${RESET}  |  ${YELLOW}${role_label}${RESET}  |  ${st}"
        echo -e "  ${MAGENTA}│${RESET}  Proto : ${CYAN}${tr}${RESET}  ${DIM}|  Addr: ${addr}  |  Ports: ${pts}${RESET}"
        echo -e "  ${MAGENTA}╰──────────────────────────────────────────────────────${RESET}"
    done
    return 0
}

bh_destroy_file() {
    local config_path="$1" bn svc
    bn=$(basename "$config_path" .toml)
    svc="backhaul-${bn}.service"
    [ -f "$config_path" ] && rm -f "$config_path" >/dev/null 2>&1
    if [ -f "${SERVICE_DIR}/${svc}" ]; then
        systemctl disable --now "$svc" >/dev/null 2>&1 || true
        rm -f "${SERVICE_DIR}/${svc}" >/dev/null 2>&1
    fi
    systemctl daemon-reload >/dev/null 2>&1 || true
}

bh_view_logs() {
    clear
    echo -e "${DIM}Press Ctrl+C to return to menu...${RESET}"
    trap 'true' INT
    journalctl -eu "$1" -n 50 -f || true
    trap - INT
    pause_enter
}

bh_manage_menu() {
    if ! has_bh_tunnels; then
        echo -e "${YELLOW}  [!] No Backhaul tunnels found.${RESET}"
        pause_enter
        return 1
    fi

    clear
    section_header "Manage Backhaul Tunnels" "انتخاب سرویس برای حذف، ری‌استارت، لاگ یا وضعیت"
    local index=1 f bn role_label port
    local -a configs=()
    for f in "$BH_DIR"/iran*.toml "$BH_DIR"/kharej*.toml; do
        [ -f "$f" ] || continue
        bn=$(basename "$f" .toml)
        if [[ "$bn" == iran* ]]; then
            role_label="IRAN"
            port="${bn#iran}"
        else
            role_label="KHAREJ"
            port="${bn#kharej}"
        fi
        configs+=("$f")
        echo -e "   ${MAGENTA}${index}${RESET} ▸ ${GREEN}${role_label}${RESET} service, Port: ${YELLOW}${port}${RESET}"
        ((index++))
    done

    echo ""
    local choice
    read -r -p "  Enter choice (0 to return): " choice
    [ "$choice" = "0" ] && return 0
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#configs[@]} )); then
        echo -e "${RED}  ✗ Invalid choice.${RESET}"; pause_enter; return 1
    fi

    local sel="${configs[$((choice - 1))]}"
    bn=$(basename "$sel" .toml)
    local svc="backhaul-${bn}.service"

    clear
    section_header "Backhaul Service: ${bn}" "${svc}"
    echo -e "   ${RED}1${RESET} ▸ Remove this tunnel"
    echo -e "   ${YELLOW}2${RESET} ▸ Restart this tunnel"
    echo -e "   ${CYAN}3${RESET} ▸ View service logs"
    echo -e "   ${BLUE}4${RESET} ▸ View service status"
    echo -e "   ${DIM}0${RESET} ▸ Back"
    echo ""
    read -r -p "  Select [0-4]: " choice
    case "$choice" in
        1)
            bh_destroy_file "$sel"
            echo -e "${GREEN}  ✓ Tunnel ${bn} deleted.${RESET}"
            pause_enter
            ;;
        2)
            systemctl restart "$svc" && echo -e "${GREEN}  ✓ Restarted ${svc}.${RESET}" || echo -e "${RED}  ✗ Failed to restart ${svc}.${RESET}"
            pause_enter
            ;;
        3) bh_view_logs "$svc" ;;
        4) clear; systemctl status "$svc" || true; pause_enter ;;
        *) return 0 ;;
    esac
}

bh_delete_menu() {
    if ! has_bh_tunnels; then
        echo -e "${YELLOW}  [!] هیچ تانل Backhaul ثبت نشده.${RESET}"
        pause_enter
        return
    fi
    bh_list_tunnels || { pause_enter; return; }
    local target f bn
    read -r -p "  Enter Backhaul Port to delete (or 'all'): " target
    target=$(sanitize "$target")
    if [ "$target" = "all" ]; then
        read -r -p "  همه تانل‌های Backhaul حذف شوند؟ [y/N]: " ans
        [ "$ans" != "y" ] && [ "$ans" != "Y" ] && return
        for f in "$BH_DIR"/iran*.toml "$BH_DIR"/kharej*.toml; do
            [ -f "$f" ] && bh_destroy_file "$f"
        done
        echo -e "${GREEN}  ✓ All Backhaul tunnels removed.${RESET}"
        pause_enter
        return
    fi
    local removed=0
    for f in "${BH_DIR}/iran${target}.toml" "${BH_DIR}/kharej${target}.toml"; do
        if [ -f "$f" ]; then
            bh_destroy_file "$f"
            removed=1
        fi
    done
    if [ "$removed" = "1" ]; then
        echo -e "${GREEN}  ✓ Backhaul tunnel port ${target} deleted.${RESET}"
    else
        echo -e "${RED}  ✗ Backhaul tunnel port ${target} not found.${RESET}"
    fi
    pause_enter
}

bh_check_status() {
    clear
    section_header "Backhaul Tunnels Status" "وضعیت سرویس‌های فعال و غیرفعال"
    bh_list_tunnels || true
    pause_enter
}

bh_remove_core() {
    if has_bh_tunnels; then
        echo -e "${RED}  ✗ First delete all Backhaul tunnels, then remove the core.${RESET}"
        pause_enter
        return 1
    fi
    read -r -p "  Remove Backhaul Core (${BH_DIR})? [y/N]: " ans
    if [ "$ans" = "y" ] || [ "$ans" = "Y" ]; then
        rm -rf "$BH_DIR"
        echo -e "${GREEN}  ✓ Backhaul Core removed.${RESET}"
    fi
    pause_enter
}

# ───────── Hawshemi Network & Limits Optimizer (Ubuntu) ─────────

bh_hawshemi_optimizer() {
    clear
    echo -e "${MAGENTA}Special thanks to Hawshemi, the author of optimizer script...${RESET}"
    local os_name=""
    if command -v lsb_release >/dev/null 2>&1; then
        os_name=$(lsb_release -is)
    elif [ -f /etc/os-release ]; then
        os_name=$(. /etc/os-release && echo "${ID:-}")
    fi
    if [ "${os_name,,}" != "ubuntu" ]; then
        echo -e "${RED}  ✗ This optimizer is only for Ubuntu.${RESET}"
        pause_enter
        return
    fi

    local SYS_PATH="/etc/sysctl.conf" PROF_PATH="/etc/profile"
    touch "$SYS_PATH" "$PROF_PATH"
    cp "$SYS_PATH" /etc/sysctl.conf.bak
    echo -e "${YELLOW}  [*] Backup saved to /etc/sysctl.conf.bak${RESET}"

    sed -i -e '/fs.file-max/d' \
        -e '/net.core.default_qdisc/d' \
        -e '/net.core.netdev_max_backlog/d' \
        -e '/net.core.optmem_max/d' \
        -e '/net.core.somaxconn/d' \
        -e '/net.core.rmem_max/d' \
        -e '/net.core.wmem_max/d' \
        -e '/net.core.rmem_default/d' \
        -e '/net.core.wmem_default/d' \
        -e '/net.ipv4.tcp_rmem/d' \
        -e '/net.ipv4.tcp_wmem/d' \
        -e '/net.ipv4.tcp_congestion_control/d' \
        -e '/net.ipv4.tcp_fastopen/d' \
        -e '/net.ipv4.tcp_fin_timeout/d' \
        -e '/net.ipv4.tcp_keepalive_time/d' \
        -e '/net.ipv4.tcp_keepalive_probes/d' \
        -e '/net.ipv4.tcp_keepalive_intvl/d' \
        -e '/net.ipv4.tcp_max_orphans/d' \
        -e '/net.ipv4.tcp_max_syn_backlog/d' \
        -e '/net.ipv4.tcp_max_tw_buckets/d' \
        -e '/net.ipv4.tcp_mem/d' \
        -e '/net.ipv4.tcp_mtu_probing/d' \
        -e '/net.ipv4.tcp_notsent_lowat/d' \
        -e '/net.ipv4.tcp_retries2/d' \
        -e '/net.ipv4.tcp_sack/d' \
        -e '/net.ipv4.tcp_dsack/d' \
        -e '/net.ipv4.tcp_slow_start_after_idle/d' \
        -e '/net.ipv4.tcp_window_scaling/d' \
        -e '/net.ipv4.tcp_adv_win_scale/d' \
        -e '/net.ipv4.tcp_ecn/d' \
        -e '/net.ipv4.tcp_ecn_fallback/d' \
        -e '/net.ipv4.tcp_syncookies/d' \
        -e '/net.ipv4.udp_mem/d' \
        -e '/net.ipv6.conf.all.disable_ipv6/d' \
        -e '/net.ipv6.conf.default.disable_ipv6/d' \
        -e '/net.ipv6.conf.lo.disable_ipv6/d' \
        -e '/net.unix.max_dgram_qlen/d' \
        -e '/vm.min_free_kbytes/d' \
        -e '/vm.swappiness/d' \
        -e '/vm.vfs_cache_pressure/d' \
        -e '/net.ipv4.conf.default.rp_filter/d' \
        -e '/net.ipv4.conf.all.rp_filter/d' \
        -e '/net.ipv4.conf.all.accept_source_route/d' \
        -e '/net.ipv4.conf.default.accept_source_route/d' \
        -e '/net.ipv4.neigh.default.gc_thresh1/d' \
        -e '/net.ipv4.neigh.default.gc_thresh2/d' \
        -e '/net.ipv4.neigh.default.gc_thresh3/d' \
        -e '/net.ipv4.neigh.default.gc_stale_time/d' \
        -e '/net.ipv4.conf.default.arp_announce/d' \
        -e '/net.ipv4.conf.lo.arp_announce/d' \
        -e '/net.ipv4.conf.all.arp_announce/d' \
        -e '/kernel.panic/d' \
        -e '/vm.dirty_ratio/d' \
        -e '/^#/d' \
        -e '/^$/d' \
        "$SYS_PATH"

    cat << EOF >> "$SYS_PATH"
fs.file-max = 67108864
net.core.default_qdisc = fq_codel
net.core.netdev_max_backlog = 32768
net.core.optmem_max = 262144
net.core.somaxconn = 65536
net.core.rmem_max = 33554432
net.core.rmem_default = 1048576
net.core.wmem_max = 33554432
net.core.wmem_default = 1048576
net.ipv4.tcp_rmem = 16384 1048576 33554432
net.ipv4.tcp_wmem = 16384 1048576 33554432
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fin_timeout = 25
net.ipv4.tcp_keepalive_time = 1200
net.ipv4.tcp_keepalive_probes = 7
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_max_orphans = 819200
net.ipv4.tcp_max_syn_backlog = 20480
net.ipv4.tcp_max_tw_buckets = 1440000
net.ipv4.tcp_mem = 65536 1048576 33554432
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_notsent_lowat = 32768
net.ipv4.tcp_retries2 = 8
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_adv_win_scale = -2
net.ipv4.tcp_ecn = 1
net.ipv4.tcp_ecn_fallback = 1
net.ipv4.tcp_syncookies = 1
net.ipv4.udp_mem = 65536 1048576 33554432
net.ipv6.conf.all.disable_ipv6 = 0
net.ipv6.conf.default.disable_ipv6 = 0
net.ipv6.conf.lo.disable_ipv6 = 0
net.unix.max_dgram_qlen = 256
vm.min_free_kbytes = 65536
vm.swappiness = 10
vm.vfs_cache_pressure = 250
net.ipv4.conf.default.rp_filter = 2
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv4.neigh.default.gc_thresh1 = 512
net.ipv4.neigh.default.gc_thresh2 = 2048
net.ipv4.neigh.default.gc_thresh3 = 16384
net.ipv4.neigh.default.gc_stale_time = 60
net.ipv4.conf.default.arp_announce = 2
net.ipv4.conf.lo.arp_announce = 2
net.ipv4.conf.all.arp_announce = 2
kernel.panic = 1
vm.dirty_ratio = 20
EOF
    sysctl -p >/dev/null 2>&1 || true

    sed -i '/ulimit -[cdfimnqlstuvx]/d' "$PROF_PATH"
    cat << 'EOF' >> "$PROF_PATH"
ulimit -c unlimited
ulimit -d unlimited
ulimit -f unlimited
ulimit -i unlimited
ulimit -l unlimited
ulimit -m unlimited
ulimit -n 1048576
ulimit -q unlimited
ulimit -s -H 65536
ulimit -s 32768
ulimit -t unlimited
ulimit -u unlimited
ulimit -v unlimited
ulimit -x unlimited
EOF

    echo -e "${GREEN}  ✓ Network & system limits optimized.${RESET}"
    local rb=""
    read -r -p "  Reboot now? (Recommended) [y/N]: " rb
    if [ "$rb" = "y" ] || [ "$rb" = "Y" ]; then
        reboot
        exit 0
    fi
    pause_enter
}

update_neco_script() {
    local tmp_file
    tmp_file=$(mktemp)
    echo -e "${CYAN}  [*] Downloading latest script from ${INSTALL_URL}...${RESET}"
    if ! curl -fsSL -o "$tmp_file" "$INSTALL_URL"; then
        echo -e "${RED}  ✗ Failed to download update.${RESET}"
        rm -f "$tmp_file"
        pause_enter
        return 1
    fi
    if ! bash -n "$tmp_file"; then
        echo -e "${RED}  ✗ Downloaded file has a syntax error; aborting.${RESET}"
        rm -f "$tmp_file"
        pause_enter
        return 1
    fi
    bash "$tmp_file" --install-only
    rm -f "$tmp_file"
    echo -e "${GREEN}  ✓ Updated cleanly! Please re-run neco-gre.${RESET}"
    pause_enter
    exit 0
}

bh_tools_menu() {
    bh_install_deps || true
    local sip ip_info country isp
    sip=$(detect_public_ip)
    ip_info=$(curl -sS --max-time 2 "http://ipwhois.app/json/${sip}" 2>/dev/null || true)
    country=$(printf '%s' "$ip_info" | jq -r '.country // "Unknown"' 2>/dev/null || echo "Unknown")
    isp=$(printf '%s' "$ip_info" | jq -r '.isp // "Unknown"' 2>/dev/null || echo "Unknown")

    while true; do
        clear
        echo -e "${CYAN}"
        cat << "EOF"
 ____  ____  ____  _  __ _     ____  _     _
/  _ \/  _ \/   _\/ |/ // \ /|/  _ \/ \ /\/ \
| | //| / \||  /  |   / | |_||| / \|| | ||| |
| |_\\| |-|||  \_ |   \ | | ||| |-||| \_/|| |_/\
\____/\_/ \|\____/\_|\_\\_/ \|\_/ \|\____/\____/

   NECO Edition • Backhaul Tools & Core
EOF
        echo -e "${RESET}${GREEN}  Script Version: ${YELLOW}${BH_VERSION}${RESET}"
        if [ -f "${BH_DIR}/backhaul_premium" ]; then
            echo -e "${GREEN}  Core Version:   ${YELLOW}$("${BH_DIR}/backhaul_premium" -v 2>/dev/null || echo unknown)${RESET} (${GREEN}Installed${RESET})"
        else
            echo -e "${GREEN}  Core Status:    ${RED}Not installed (Use option 5)${RESET}"
        fi
        echo -e "${GREEN}  Core Source:    ${YELLOW}${REPO_RAW}${RESET}"
        echo -e "${DIM}  ──────────────────────────────────────────────────────${RESET}"
        echo -e "  ${CYAN}IP:${RESET} ${sip:-Unknown}  |  ${CYAN}Location:${RESET} ${country}  |  ${CYAN}ISP:${RESET} ${isp}"
        echo -e "${DIM}  ──────────────────────────────────────────────────────${RESET}"
        echo -e "   ${GREEN}1${RESET} ▸ Configure new Reverse (Backhaul) tunnel"
        echo -e "   ${RED}2${RESET} ▸ Manage Backhaul tunnels (Remove/Restart/Logs/Status)"
        echo -e "   ${CYAN}3${RESET} ▸ Check Backhaul tunnels status"
        echo -e "   ${YELLOW}4${RESET} ▸ Optimize network & system limits (Hawshemi)"
        echo -e "   ${MAGENTA}5${RESET} ▸ Update & Install Backhaul Core (from your repo)"
        echo -e "   ${BLUE}6${RESET} ▸ Update NECO script (from your repo)"
        echo -e "   ${RED}7${RESET} ▸ Remove Backhaul Core"
        echo -e "   ${DIM}0${RESET} ▸ Back"
        echo ""
        local bch
        read -r -p "  Select [0-7]: " bch
        case "$bch" in
            1) bh_configure_tunnel ;;
            2) bh_manage_menu ;;
            3) bh_check_status ;;
            4) bh_hawshemi_optimizer ;;
            5) bh_download_core "menu" ;;
            6) update_neco_script ;;
            7) bh_remove_core ;;
            0) return 0 ;;
            *) echo -e "${RED}  ✗ گزینه نامعتبر.${RESET}"; sleep 1 ;;
        esac
    done
}

# ───────── Interactive Menu Actions (Direct GRE + Unified Hub) ─────────

add_gre_tunnel() {
    section_header "Add New Tunnel • Direct (Plain GRE)" "ساخت تانل مستقیم Plain GRE + ساخت خودکار لینک نصب سرور مقابل"

    echo -e "  ${DIM}راهنمای چندتانله:${RESET}"
    echo -e "  ${DIM}• یک ایران ➔ چند خارج: روی همین ایران برای هر خارج یک ID جدا و پورت‌های جدا بده.${RESET}"
    echo -e "  ${DIM}• چند ایران ➔ یک خارج: روی هر ایران یک ID متفاوت بده (1، 2، 3...) و لینک آخر را روی همان خارج بزن.${RESET}"
    echo ""

    local next_id=1
    if [[ -s "$CONF_FILE" ]]; then
        echo -ne "  ${DIM}ID های ثبت‌شده روی این سرور: ${YELLOW}"
        awk -F'|' 'NF && $1!~/^#/{printf "%s ", $1}' "$CONF_FILE"
        echo -e "${RESET}"
        while grep -q "^${next_id}|" "$CONF_FILE"; do
            next_id=$((next_id + 1))
        done
    fi

    read -r -p "  1) Tunnel ID [1-224, پیشنهادی: ${next_id} => 10.214.${next_id}.0/30]: " TUN_ID
    TUN_ID=$(sanitize "${TUN_ID:-$next_id}")
    if ! [[ "$TUN_ID" =~ ^[1-9][0-9]*$ ]] || (( TUN_ID > 224 )); then
        echo -e "${RED}  ✗ شناسه تانل باید بین 1 تا 224 باشد.${RESET}"; pause_enter; return
    fi
    if grep -q "^${TUN_ID}|" "$CONF_FILE"; then
        echo -e "${RED}  ✗ این ID قبلاً روی این سرور ثبت شده است.${RESET}"; pause_enter; return
    fi

    echo ""
    echo -e "  ${BOLD}2) موقعیت این سرور (Server Location):${RESET}"
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}IRAN${RESET}    ${DIM}(سرور ایران)${RESET}"
    echo -e "   ${YELLOW}${BOLD}2${RESET} ▸ ${BOLD}FOREIGN${RESET} ${DIM}(سرور خارج)${RESET}"
    read -r -p "  Select [1-2]: " LOC
    local ROLE=""
    [[ "$LOC" == "1" ]] && ROLE="iran"
    [[ "$LOC" == "2" ]] && ROLE="foreign"
    [[ -z "$ROLE" ]] && { echo -e "${RED}  ✗ انتخاب نامعتبر.${RESET}"; pause_enter; return; }

    local my_ip def_ir="" def_fo=""
    my_ip=$(detect_public_ip)
    [[ "$ROLE" == "iran" ]] && def_ir="$my_ip" || def_fo="$my_ip"

    echo ""
    if [[ -n "$def_ir" ]]; then
        read -r -p "  3) IRAN Server IP [پیش‌فرض: ${def_ir}]: " IP_IR
        IP_IR=$(sanitize "${IP_IR:-$def_ir}")
    else
        read -r -p "  3) IRAN Server IP: " IP_IR
        IP_IR=$(sanitize "$IP_IR")
    fi

    if [[ -n "$def_fo" ]]; then
        read -r -p "  4) FOREIGN Server IP [پیش‌فرض: ${def_fo}]: " IP_FO
        IP_FO=$(sanitize "${IP_FO:-$def_fo}")
    else
        read -r -p "  4) FOREIGN Server IP: " IP_FO
        IP_FO=$(sanitize "$IP_FO")
    fi

    [[ -z "$IP_IR" || -z "$IP_FO" ]] && { echo -e "${RED}  ✗ آی‌پی‌ها نباید خالی باشند.${RESET}"; pause_enter; return; }

    echo ""
    echo -e "  ${BOLD}5) فوروارد مود (Forward Mode):${RESET}"
    echo -e "   ${GREEN}${BOLD}1${RESET} ▸ ${BOLD}SNAT${RESET}    ${DIM}• پیش‌فرض (سریع و پایدار با IP تانل 10.214.${TUN_ID}.2)${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}Real IP${RESET} ${DIM}• حفظ آی‌پی واقعی کاربر (سازگار با چند ایران به یک خارج)${RESET}"
    read -r -p "  Select [1-2, default: 1]: " M_OPT
    local MODE="snat"
    [[ "$M_OPT" == "2" ]] && MODE="realip"

    local PORTS="-"
    if [[ "$ROLE" == "iran" ]]; then
        local existing_ir_tuns
        existing_ir_tuns=$(awk -F'|' '$2=="iran"{c++} END{print c+0}' "$CONF_FILE")
        echo ""
        if (( existing_ir_tuns > 0 )); then
            echo -e "  ${YELLOW}نکته (1 ایران ➔ چند خارج): پورت‌های تانل‌های قبلی روی این سرور:${RESET}"
            awk -F'|' '$2=="iran"{printf "    • Tunnel #%s (%s) => Ports: %s\n", $1, $4, $5}' "$CONF_FILE"
            echo -e "  ${DIM}برای خارج جدید پورت یا رنج جداگانه وارد کن.${RESET}"
        fi
        while true; do
            read -r -p "  6) پورت‌های فوروارد (دستی؛ مثال: 443 یا 443,8443 یا 10000:20000): " IN_P
            PORTS=$(sanitize "$IN_P")
            if valid_ports_spec "$PORTS"; then
                break
            fi
            echo -e "${RED}  ✗ پورت معتبر وارد کن (حالت all وجود ندارد؛ مثال: 443,8443 یا 10000:20000).${RESET}"
        done
    fi

    save_tunnel_row "$TUN_ID" "$ROLE" "$IP_IR" "$IP_FO" "$PORTS" "$MODE"
    if ! start_tunnel_runtime "$TUN_ID" "$ROLE" "$IP_IR" "$IP_FO" "$PORTS" "$MODE"; then
        local tmp
        tmp=$(mktemp) && awk -F'|' -v id="$TUN_ID" '$1 != id' "$CONF_FILE" > "$tmp" && mv -f "$tmp" "$CONF_FILE"
        pause_enter
        return
    fi
    rebuild_nat
    echo -e "${GREEN}${BOLD}  ✓ تانل neco-${TUN_ID} ($(get_subnet "$TUN_ID").0/30) روی این سرور فعال شد!${RESET}"

    print_peer_setup_cmd "$TUN_ID" "$ROLE" "$IP_IR" "$IP_FO" "$MODE" 0
    pause_enter
}

add_tunnel() {
    section_header "Add New Tunnel" "انتخاب نوع تانل: Direct (مستقیم) یا Reverse (معکوس / Backhaul)"
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Direct${RESET}   ${DIM}• تانل مستقیم (Plain GRE)${RESET}"
    echo -e "   ${MAGENTA}${BOLD}2${RESET} ▸ ${BOLD}Reverse${RESET}  ${DIM}• تانل معکوس (تمام پروتکل‌های Backhaul)${RESET}"
    echo -e "   ${DIM}${BOLD}0${RESET} ▸ ${DIM}Back${RESET}"
    echo ""
    local ttype dopt
    read -r -p "  Select [0-2]: " ttype
    case "$ttype" in
        1)
            section_header "Direct Tunnel" "پروتکل‌های تانل مستقیم"
            echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Plain GRE${RESET}  ${DIM}• متود کلاسیک GRE (چندتانله • SNAT / Real IP)${RESET}"
            echo -e "   ${DIM}${BOLD}0${RESET} ▸ ${DIM}Back${RESET}"
            echo ""
            read -r -p "  Select [0-1]: " dopt
            case "$dopt" in
                1) add_gre_tunnel ;;
                *) return ;;
            esac
            ;;
        2)
            bh_configure_tunnel
            ;;
        *) return ;;
    esac
}

list_gre_tunnels() {
    if ! has_gre_tunnels; then
        echo -e "${YELLOW}  [!] هیچ تانل Direct (GRE) ثبت نشده است.${RESET}"
        return 1
    fi

    local id role ip_ir ip_fo ports mode _extra subnet st count=0
    while IFS='|' read -r id role ip_ir ip_fo ports mode _extra; do
        [[ -z "$id" || "$id" == \#* ]] && continue
        mode=$(normalize_mode "$mode" "${_extra:-}")
        subnet=$(get_subnet "$id")
        ip link show "neco-${id}" >/dev/null 2>&1 && st="${GREEN}● UP${RESET}" || st="${RED}○ DOWN${RESET}"
        echo -e "  ${CYAN}╭─${RESET} ${BOLD}GRE Tunnel #${id}${RESET} ${DIM}(neco-${id})${RESET}  |  ${YELLOW}${role^^}${RESET}  |  ${st}"
        echo -e "  ${CYAN}│${RESET}  Public: ${ip_ir} ⇄ ${ip_fo}"
        echo -e "  ${CYAN}│${RESET}  Local : ${CYAN}${subnet}.0/30${RESET} ${DIM}(IR: ${subnet}.2 ⇄ FO: ${subnet}.1)${RESET}"
        echo -e "  ${CYAN}│${RESET}  Mode  : ${GREEN}${mode}${RESET}  ${DIM}|  Ports: ${ports}${RESET}"
        echo -e "  ${CYAN}╰──────────────────────────────────────────────────────${RESET}"
        count=$((count + 1))
    done < "$CONF_FILE"
    (( count > 0 )) && return 0 || return 1
}

list_all_tunnels() {
    section_header "Tunnel List" "لیست تانل‌های Direct (GRE) و Reverse (Backhaul)"
    local found=0
    if has_gre_tunnels; then
        echo -e "  ${CYAN}${BOLD}── Direct (Plain GRE) ──${RESET}"
        list_gre_tunnels && found=1
    fi
    if has_bh_tunnels; then
        [ "$found" = "1" ] && echo ""
        echo -e "  ${MAGENTA}${BOLD}── Reverse (Backhaul) ──${RESET}"
        bh_list_tunnels && found=1
    fi
    if [ "$found" = "0" ]; then
        echo -e "${YELLOW}  [!] هیچ تانلی ثبت نشده است.${RESET}"
        return 1
    fi
    return 0
}

show_peer_cmd_menu() {
    section_header "Peer Setup Link (GRE)" "دریافت مجدد دستور نصب تک‌خطی سرور مقابل"
    list_gre_tunnels || { pause_enter; return; }
    read -r -p "  Enter Tunnel ID to generate Peer Setup Link: " TID
    TID=$(sanitize "$TID")
    if ! grep -q "^${TID}|" "$CONF_FILE"; then
        echo -e "${RED}  ✗ تانل پیدا نشد.${RESET}"; pause_enter; return
    fi
    local id role ip_ir ip_fo ports mode _extra
    IFS='|' read -r id role ip_ir ip_fo ports mode _extra <<< "$(grep "^${TID}|" "$CONF_FILE" | head -n1)"
    mode=$(normalize_mode "$mode" "${_extra:-}")
    print_peer_setup_cmd "$id" "$role" "$ip_ir" "$ip_fo" "$mode" 0
    pause_enter
}

bulk_update() {
    section_header "Bulk Update (GRE)" "تغییر دسته‌ای IP سرور ایران/خارج و Forward Mode روی همه تانل‌های GRE"
    if ! has_gre_tunnels; then
        echo -e "${YELLOW}  [!] هیچ تانل GRE برای آپدیت وجود ندارد.${RESET}"; pause_enter; return
    fi

    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Change IRAN IP (All)${RESET}      ${DIM}• تغییر IP سرور ایران روی همه تانل‌ها${RESET}"
    echo -e "   ${YELLOW}${BOLD}2${RESET} ▸ ${BOLD}Change FOREIGN IP (All)${RESET}   ${DIM}• تغییر IP سرور خارج روی همه تانل‌ها${RESET}"
    echo -e "   ${GREEN}${BOLD}3${RESET} ▸ ${BOLD}Change Forward Mode (All)${RESET} ${DIM}• تغییر دسته‌ای snat / realip${RESET}"
    echo -e "   ${BLUE}${BOLD}4${RESET} ▸ ${BOLD}Rebuild All Tunnels${RESET}        ${DIM}• ری‌استارت و اعمال مجدد همه تانل‌ها${RESET}"
    echo -e "   ${DIM}${BOLD}0${RESET} ▸ ${DIM}Back${RESET}"
    read -r -p "  Select [0-4]: " B_OPT

    local new_val="" show_cmds=0
    case "$B_OPT" in
        1)
            read -r -p "  New IRAN IP for ALL tunnels: " new_val
            new_val=$(sanitize "$new_val")
            [[ -z "$new_val" ]] && return
            show_cmds=1
            ;;
        2)
            read -r -p "  New FOREIGN IP for ALL tunnels: " new_val
            new_val=$(sanitize "$new_val")
            [[ -z "$new_val" ]] && return
            show_cmds=1
            ;;
        3)
            echo -e "   ${GREEN}1${RESET} ▸ snat   ${CYAN}2${RESET} ▸ realip"
            read -r -p "  New Forward Mode [1-2]: " NM_OPT
            [[ "$NM_OPT" == "1" ]] && new_val="snat"
            [[ "$NM_OPT" == "2" ]] && new_val="realip"
            [[ -z "$new_val" ]] && return
            show_cmds=1
            ;;
        4)
            apply_all
            pause_enter
            return
            ;;
        *) return ;;
    esac

    local tmp raw_line id role ip_ir ip_fo ports mode _extra
    tmp=$(mktemp) || return
    while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
        [[ -z "$raw_line" ]] && continue
        if [[ "$raw_line" == \#* ]]; then
            printf '%s\n' "$raw_line" >> "$tmp"
            continue
        fi
        IFS='|' read -r id role ip_ir ip_fo ports mode _extra <<< "$raw_line"
        mode=$(normalize_mode "$mode" "${_extra:-}")
        case "$B_OPT" in
            1) ip_ir="$new_val" ;;
            2) ip_fo="$new_val" ;;
            3) mode="$new_val" ;;
        esac
        printf '%s|%s|%s|%s|%s|%s\n' "$id" "$role" "$ip_ir" "$ip_fo" "$ports" "$mode" >> "$tmp"
    done < "$CONF_FILE"
    mv -f "$tmp" "$CONF_FILE" || { rm -f "$tmp"; return; }

    apply_all

    if [[ "$show_cmds" == "1" ]]; then
        echo ""
        read -r -p "  دستورهای آپدیت خودکار برای سرور(های) مقابل نمایش داده شوند؟ [Y/n]: " SC
        if [[ "$SC" != "n" && "$SC" != "N" ]]; then
            while IFS='|' read -r id role ip_ir ip_fo ports mode _extra; do
                [[ -z "$id" || "$id" == \#* ]] && continue
                mode=$(normalize_mode "$mode" "${_extra:-}")
                print_peer_setup_cmd "$id" "$role" "$ip_ir" "$ip_fo" "$mode" 1
            done < "$CONF_FILE"
        fi
        pause_enter
    fi
}

edit_single_tunnel() {
    section_header "Edit Single GRE Tunnel" "ویرایش تکی IP، پورت یا فوروارد مود"
    list_gre_tunnels || { pause_enter; return; }
    read -r -p "  Enter Tunnel ID to edit: " TID
    TID=$(sanitize "$TID")
    if ! grep -q "^${TID}|" "$CONF_FILE"; then
        echo -e "${RED}  ✗ تانل پیدا نشد.${RESET}"; pause_enter; return
    fi

    local id role ip_ir ip_fo ports mode _extra
    IFS='|' read -r id role ip_ir ip_fo ports mode _extra <<< "$(grep "^${TID}|" "$CONF_FILE" | head -n1)"
    mode=$(normalize_mode "$mode" "${_extra:-}")

    echo ""
    read -r -p "  New IRAN IP [current: ${ip_ir}]: " n_ir
    read -r -p "  New FOREIGN IP [current: ${ip_fo}]: " n_fo
    echo -e "   ${GREEN}1${RESET} ▸ snat   ${CYAN}2${RESET} ▸ realip   ${DIM}(Enter = بدون تغییر: ${mode})${RESET}"
    read -r -p "  Forward Mode: " n_m
    local n_ports="$ports"
    if [[ "$role" == "iran" ]]; then
        read -r -p "  New Ports (دستی؛ مثال: 443,8443 یا 10000:20000) [current: ${ports}]: " np
        if [[ -n "$(sanitize "$np")" ]]; then
            n_ports=$(sanitize "$np")
        fi
        if ! valid_ports_spec "$n_ports"; then
            echo -e "${RED}  ✗ فرمت پورت نامعتبر است (پورت دستی مثل 443,8443 وارد کن).${RESET}"; pause_enter; return
        fi
    fi

    ip_ir=$(sanitize "${n_ir:-$ip_ir}")
    ip_fo=$(sanitize "${n_fo:-$ip_fo}")
    [[ "$n_m" == "1" ]] && mode="snat"
    [[ "$n_m" == "2" ]] && mode="realip"

    save_tunnel_row "$id" "$role" "$ip_ir" "$ip_fo" "$n_ports" "$mode"
    start_tunnel_runtime "$id" "$role" "$ip_ir" "$ip_fo" "$n_ports" "$mode"
    rebuild_nat
    echo -e "${GREEN}  ✓ تانل #${id} ویرایش و مجدداً اعمال شد.${RESET}"
    print_peer_setup_cmd "$id" "$role" "$ip_ir" "$ip_fo" "$mode" 1
    pause_enter
}

test_tunnel() {
    section_header "Ping / Test Tunnel (GRE)" "تست اتصال داخل تانل GRE"
    list_gre_tunnels || { pause_enter; return; }
    read -r -p "  Enter Tunnel ID to ping: " TID
    TID=$(sanitize "$TID")
    if ! grep -q "^${TID}|" "$CONF_FILE"; then
        echo -e "${RED}  ✗ تانل پیدا نشد.${RESET}"; pause_enter; return
    fi
    local id role ip_ir ip_fo ports mode _extra subnet peer_ip
    IFS='|' read -r id role ip_ir ip_fo ports mode _extra <<< "$(grep "^${TID}|" "$CONF_FILE" | head -n1)"
    subnet=$(get_subnet "$id")
    peer_ip="${subnet}.1"
    [[ "$role" == "foreign" ]] && peer_ip="${subnet}.2"

    echo -e "${CYAN}  [*] Pinging ${peer_ip} via neco-${TID}...${RESET}"
    if ping -c 3 -W 2 "$peer_ip"; then
        echo -e "\n${GREEN}${BOLD}  ✓ اتصال برقرار است!${RESET}"
    else
        echo -e "\n${RED}${BOLD}  ✗ پاسخی دریافت نشد.${RESET}"
        [[ "$role" == "iran" ]] && echo -e "${YELLOW}  نکته: چون روی سرور خارج قانون DROP برای ICMP فعال است، برای تست از سمت خارج به ایران پینگ بگیر.${RESET}"
    fi
    pause_enter
}

delete_gre_tunnel() {
    list_gre_tunnels || { pause_enter; return; }
    read -r -p "  Enter GRE Tunnel ID or 'all': " DID
    DID=$(sanitize "$DID")
    if [[ "$DID" == "all" ]]; then
        read -r -p "  همه تانل‌های GRE حذف شوند؟ [y/N]: " CONF
        [[ "$CONF" != "y" && "$CONF" != "Y" ]] && return
        local id rest
        while IFS='|' read -r id rest; do
            [[ -n "$id" && "$id" != \#* ]] && stop_tunnel_runtime "$id"
        done < "$CONF_FILE"
        : > "$CONF_FILE"
        rebuild_nat
        echo -e "${GREEN}  ✓ همه تانل‌های GRE حذف شدند.${RESET}"
        pause_enter
    elif grep -q "^${DID}|" "$CONF_FILE"; then
        stop_tunnel_runtime "$DID"
        local tmp
        tmp=$(mktemp)
        awk -F'|' -v id="$DID" '$1 != id' "$CONF_FILE" > "$tmp" && mv -f "$tmp" "$CONF_FILE"
        rebuild_nat
        echo -e "${GREEN}  ✓ تانل GRE #${DID} حذف شد.${RESET}"
        pause_enter
    else
        echo -e "${RED}  ✗ تانل پیدا نشد.${RESET}"
        pause_enter
    fi
}

delete_tunnel() {
    section_header "Delete Tunnel" "حذف تانل‌های Direct (GRE) یا Reverse (Backhaul)"
    local g=0 b=0 dch
    has_gre_tunnels && g=1
    has_bh_tunnels && b=1

    if [ "$g" = "0" ] && [ "$b" = "0" ]; then
        echo -e "${YELLOW}  [!] هیچ تانلی برای حذف وجود ندارد.${RESET}"
        pause_enter
        return
    elif [ "$g" = "1" ] && [ "$b" = "0" ]; then
        delete_gre_tunnel
    elif [ "$g" = "0" ] && [ "$b" = "1" ]; then
        bh_delete_menu
    else
        echo -e "   ${CYAN}1${RESET} ▸ Delete Direct (GRE) Tunnel"
        echo -e "   ${MAGENTA}2${RESET} ▸ Delete Reverse (Backhaul) Tunnel"
        echo -e "   ${DIM}0${RESET} ▸ Back"
        echo ""
        read -r -p "  Select [0-2]: " dch
        case "$dch" in
            1) delete_gre_tunnel ;;
            2) bh_delete_menu ;;
            *) return ;;
        esac
    fi
}

# ───────── Entrypoint ─────────

case "${1:-}" in
    --restore)
        apply_all
        exit 0
        ;;
    --quick)
        shift
        run_quick_mode "$@"
        ;;
    --bh-quick)
        shift
        bh_quick_mode "$@"
        ;;
    --backhaul)
        bh_tools_menu
        exit 0
        ;;
esac

setup_persistence

while true; do
    show_banner
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Add New Tunnel${RESET}          ${DIM}• [1] Direct (GRE)  |  [2] Reverse (Backhaul)${RESET}"
    echo -e "   ${GREEN}${BOLD}2${RESET} ▸ ${BOLD}Bulk Update (GRE)${RESET}       ${DIM}• تغییر دسته‌ای IP ایران/خارج و Forward Mode${RESET}"
    echo -e "   ${MAGENTA}${BOLD}3${RESET} ▸ ${BOLD}Peer Setup Link (GRE)${RESET}   ${DIM}• دریافت مجدد دستور نصب تک‌خطی سرور مقابل${RESET}"
    echo -e "   ${CYAN}${BOLD}4${RESET} ▸ ${BOLD}Edit Single Tunnel (GRE)${RESET}${DIM}• ویرایش تکی یک تانل (IP، پورت، مود)${RESET}"
    echo -e "   ${BLUE}${BOLD}5${RESET} ▸ ${BOLD}List Tunnels${RESET}            ${DIM}• نمایش تانل‌های GRE و Backhaul${RESET}"
    echo -e "   ${YELLOW}${BOLD}6${RESET} ▸ ${BOLD}Ping / Test Tunnel (GRE)${RESET}${DIM}• تست اتصال داخل تانل GRE${RESET}"
    echo -e "   ${RED}${BOLD}7${RESET} ▸ ${BOLD}Delete Tunnel${RESET}           ${DIM}• حذف تانل‌های GRE یا Backhaul${RESET}"
    echo -e "   ${MAGENTA}${BOLD}8${RESET} ▸ ${BOLD}Backhaul Tools & Core${RESET}   ${DIM}• مدیریت، لاگ، آپدیت هسته و بهینه‌ساز شبکه${RESET}"
    echo -e "   ${DIM}${BOLD}0${RESET} ▸ ${DIM}Exit${RESET}"
    echo -e "${DIM}  ──────────────────────────────────────────────────────${RESET}"
    read -r -p "  Select [0-8]: " CH
    case "$CH" in
        1) add_tunnel ;;
        2) bulk_update ;;
        3) show_peer_cmd_menu ;;
        4) edit_single_tunnel ;;
        5) list_all_tunnels; pause_enter ;;
        6) test_tunnel ;;
        7) delete_tunnel ;;
        8) bh_tools_menu ;;
        0) exit 0 ;;
        *) echo -e "${RED}  ✗ گزینه نامعتبر.${RESET}" ;;
    esac
    echo ""
done
NECO_EOF

cat << 'BH_WRAP_EOF' > "$BACKHAUL_BIN"
#!/usr/bin/env bash
exec /usr/local/bin/neco-gre --backhaul "$@"
BH_WRAP_EOF

chmod +x "$BIN_PATH" "$BACKHAUL_BIN"

if [ "${1:-}" = "--install-only" ]; then
    echo "[+] NECO Tunnel Manager (Direct GRE + Reverse Backhaul) updated!"
    exit 0
elif [ $# -gt 0 ]; then
    exec "$BIN_PATH" "$@"
else
    echo "[+] NECO Tunnel Manager (Direct GRE + Reverse Backhaul) installed!"
    echo "    Commands: neco-gre  |  neco-backhaul"
    exec "$BIN_PATH"
fi

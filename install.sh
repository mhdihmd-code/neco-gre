#!/usr/bin/env bash
set -euo pipefail

if [[ "$(id -u)" -ne 0 ]]; then
    echo "Please run as root (sudo -i)"
    exit 1
fi

BIN_PATH="/usr/local/bin/neco-gre"
CONF_DIR="/etc/neco-gre"
CONF_FILE="$CONF_DIR/tunnels.conf"
SVC_FILE="/etc/systemd/system/neco-gre.service"

mkdir -p "$CONF_DIR"
touch "$CONF_FILE"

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

INSTALL_URL="https://raw.githubusercontent.com/mhdihmd-code/neco-gre/main/install.sh"
BIN_PATH="/usr/local/bin/neco-gre"
CONF_DIR="/etc/neco-gre"
CONF_FILE="$CONF_DIR/tunnels.conf"
SVC_FILE="/etc/systemd/system/neco-gre.service"

mkdir -p "$CONF_DIR"
touch "$CONF_FILE"

# Format in tunnels.conf:
# ID|ROLE|IP_IRAN|IP_FOREIGN|PORTS|SSH_PORT|FWD_MODE|SUBNET

# ───────── Helpers ─────────

sanitize() {
    local v="${1:-}"
    v="${v//|/}"
    echo "${v// /}"
}

valid_subnet_prefix() {
    local s="${1:-}"
    if [[ "$s" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        local o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}"
        (( o1 >= 1 && o1 <= 223 && o2 >= 0 && o2 <= 255 && o3 >= 0 && o3 <= 255 )) && return 0
    fi
    return 1
}

gen_random_subnet() {
    local extra_file="${1:-}" a b sub esc tries=0
    while (( tries < 250 )); do
        a=$(( 20 + RANDOM % 230 ))
        [[ "$a" == "66" ]] && continue
        b=$(( 1 + RANDOM % 254 ))
        sub="10.${a}.${b}"
        esc="${sub//./\\.}"
        if grep -Eq "\|${esc}$" "$CONF_FILE" 2>/dev/null; then
            tries=$((tries + 1)); continue
        fi
        if [[ -n "$extra_file" ]] && grep -Eq "\|${esc}$" "$extra_file" 2>/dev/null; then
            tries=$((tries + 1)); continue
        fi
        if ip -4 addr show 2>/dev/null | grep -Fq " ${sub}."; then
            tries=$((tries + 1)); continue
        fi
        echo "$sub"
        return 0
    done
    echo "10.$(( 20 + RANDOM % 230 )).$(( 1 + RANDOM % 254 ))"
}

resolve_subnet() {
    local id="${1:-1}" sub="${2:-}"
    if [[ -n "$sub" ]] && valid_subnet_prefix "$sub"; then
        echo "$sub"
    else
        echo "10.200.$((29 + id))"
    fi
}

detect_public_ip() {
    local ip=""
    ip=$(curl -4 -fsS --max-time 3 https://api.ipify.org 2>/dev/null || true)
    if [[ -z "$ip" ]]; then
        ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
    fi
    echo "$ip"
}

get_bind_ip_for() {
    local remote="$1" fallback="$2" src=""
    src=$(ip -4 route get "$remote" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
    echo "${src:-$fallback}"
}

valid_ports_spec() {
    local spec="${1// /}"
    [[ "$spec" == "all" || "$spec" == "-" ]] && return 0
    [[ -z "$spec" ]] && return 1
    local arr item a b
    IFS=',' read -ra arr <<< "$spec"
    for item in "${arr[@]}"; do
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

get_protected_ssh_ports() {
    local user_ssh="${1:-22}" active_ssh=""
    [[ -n "${SSH_CONNECTION:-}" ]] && active_ssh=$(echo "$SSH_CONNECTION" | awk '{print $4}')
    {
        echo "22"
        echo "$user_ssh"
        [[ -n "$active_ssh" ]] && echo "$active_ssh"
        sshd -T 2>/dev/null | awk '/^port /{print $2}' || true
    } | grep -E '^[0-9]+$' | sort -un
}

section_header() {
    local title="$1" sub="${2:-}"
    echo ""
    echo -e "${MAGENTA}${BOLD}  ◈ ${title}${RESET}"
    [[ -n "$sub" ]] && echo -e "${DIM}    ${sub}${RESET}"
    echo -e "${DIM}  ──────────────────────────────────────────────────────${RESET}"
}

show_banner() {
    local total=0 active=0 ir_cnt=0 fo_cnt=0 id role ip_ir ip_fo ports ssh mode subnet
    while IFS='|' read -r id role ip_ir ip_fo ports ssh mode subnet; do
        [[ -z "$id" || "$id" == \#* ]] && continue
        total=$((total + 1))
        [[ "$role" == "iran" ]] && ir_cnt=$((ir_cnt + 1)) || fo_cnt=$((fo_cnt + 1))
        ip link show "neco-${id}" >/dev/null 2>&1 && active=$((active + 1))
    done < "$CONF_FILE"

    echo -e "${CYAN}${BOLD}"
    echo "  ╭──────────────────────────────────────────────────────╮"
    echo "  │  ⚡ NECO GRE MANAGER  •  Multi-Tunnel Plain GRE      │"
    echo "  │  ${DIM}یک ایران ⇄ چند خارج  |  چند ایران ⇄ یک خارج  |  نصب آسان${RESET}${CYAN}${BOLD} │"
    echo "  ├──────────────────────────────────────────────────────┤"
    echo -e "  │  ${GREEN}● Active: ${active}/${total}${RESET}  ${DIM}|${RESET}  ${CYAN}IR:${ir_cnt}${RESET} ${YELLOW}FO:${fo_cnt}${RESET}  ${DIM}|${RESET}  ${BLUE}Auto-Boot: ON${RESET}${CYAN}${BOLD}       │"
    echo "  ╰──────────────────────────────────────────────────────╯"
    echo -e "${RESET}"
}

save_tunnel_row() {
    local tid="$1" nrole="$2" nir="$3" nfo="$4" nports="$5" nssh="$6" nmode="$7" nsub="$8"
    local tmp found=0 raw_line
    tmp=$(mktemp) || return 1
    while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
        [[ -z "$raw_line" ]] && continue
        if [[ "$raw_line" == \#* ]]; then
            printf '%s\n' "$raw_line" >> "$tmp"
            continue
        fi
        if [[ "${raw_line%%|*}" == "$tid" ]]; then
            printf '%s|%s|%s|%s|%s|%s|%s|%s\n' "$tid" "$nrole" "$nir" "$nfo" "$nports" "$nssh" "$nmode" "$nsub" >> "$tmp"
            found=1
        else
            printf '%s\n' "$raw_line" >> "$tmp"
        fi
    done < "$CONF_FILE"
    if [[ "$found" == "0" ]]; then
        printf '%s|%s|%s|%s|%s|%s|%s|%s\n' "$tid" "$nrole" "$nir" "$nfo" "$nports" "$nssh" "$nmode" "$nsub" >> "$tmp"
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

# ───────── Peer One-Line Command Generator ─────────

print_peer_setup_cmd() {
    local id="$1" local_role="$2" ip_ir="$3" ip_fo="$4" mode="$5" subnet="$6" force_flag="${7:-0}"
    local peer_role="foreign" peer_label="سرور خارج (${ip_fo})" extra_args=""
    if [[ "$local_role" == "foreign" ]]; then
        peer_role="iran"
        peer_label="سرور ایران (${ip_ir})"
        extra_args=" --ports all --ssh 22"
    fi
    local f_arg=""
    [[ "$force_flag" == "1" ]] && f_arg=" --force"

    local cmd_full="bash <(curl -fsSL ${INSTALL_URL}) --quick --id ${id} --role ${peer_role} --iran ${ip_ir} --foreign ${ip_fo} --subnet ${subnet}${extra_args} --mode ${mode}${f_arg}"
    local cmd_local="neco-gre --quick --id ${id} --role ${peer_role} --iran ${ip_ir} --foreign ${ip_fo} --subnet ${subnet}${extra_args} --mode ${mode}${f_arg}"

    echo ""
    echo -e "  ${GREEN}${BOLD}╭─ 🚀 دستور نصب و کانفیگ خودکار روی ${peer_label} ─────────${RESET}"
    echo -e "  ${GREEN}│${RESET}  ${DIM}Local Net: ${CYAN}${subnet}.0/30${DIM} (IR: ${subnet}.2 ⇄ FO: ${subnet}.1)${RESET}"
    echo -e "  ${GREEN}│${RESET}  ${DIM}این دستور را کپی کن و روی سرور مقابل بزن (حتی اگر اسکریپت نصب نباشد):${RESET}"
    echo -e "  ${GREEN}│${RESET}"
    echo -e "  ${YELLOW}${cmd_full}${RESET}"
    echo -e "  ${GREEN}│${RESET}"
    echo -e "  ${GREEN}│${RESET}  ${DIM}اگر neco-gre قبلاً روی سرور مقابل نصب است، همین دستور کوتاه کافیست:${RESET}"
    echo -e "  ${CYAN}${cmd_local}${RESET}"
    if [[ "$peer_role" == "iran" ]]; then
        echo -e "  ${GREEN}│${RESET}  ${DIM}نکته: اگر این سرور ایران به چند خارج وصل می‌شود، --ports all را به پورت دلخواه (مثلاً 443,8443) تغییر بده.${RESET}"
    fi
    echo -e "  ${GREEN}${BOLD}╰──────────────────────────────────────────────────────${RESET}"
}

# ───────── Core Tunnel Engine (Classic Plain GRE) ─────────

stop_tunnel_runtime() {
    local id="$1"
    local dev="neco-${id}"
    local tbl=$((1000 + id)) prio

    del_rules_by_tag "neco-tun-${id}" "exact"
    ip link set "$dev" down 2>/dev/null || true
    ip link del "$dev" 2>/dev/null || ip tunnel del "$dev" 2>/dev/null || true

    # Flush any policy routing rules linked to this tunnel's table regardless of old subnet
    ip rule show 2>/dev/null | awk -v t="lookup ${tbl}" 'index($0, t){gsub(":", "", $1); print $1}' | while read -r prio; do
        [[ -n "$prio" ]] && ip rule del priority "$prio" 2>/dev/null || true
    done
    ip route flush table "$tbl" 2>/dev/null || true
}

start_tunnel_runtime() {
    local id="$1" role="$2" ip_ir="$3" ip_fo="$4" ports="$5" ssh="$6" mode="$7" subnet="$8"
    subnet=$(resolve_subnet "$id" "$subnet")
    local dev="neco-${id}"
    local ir_tun="${subnet}.2"
    local fo_tun="${subnet}.1"
    local tbl=$((1000 + id))
    local tag="neco-tun-${id}"
    local bind_ip

    stop_tunnel_runtime "$id"
    modprobe ip_gre 2>/dev/null || true

    if [[ "$role" == "iran" ]]; then
        bind_ip=$(get_bind_ip_for "$ip_fo" "$ip_ir")
        echo -e "${CYAN}  [*] Starting IRAN GRE ${dev} (${ir_tun}/30 ➔ ${ip_fo})...${RESET}"
        if ! ip tunnel add "$dev" mode gre local "$bind_ip" remote "$ip_fo" ttl 255; then
            echo -e "${RED}  ✗ خطا در ساخت ${dev}! بررسی کن تانل دیگری دقیقاً با همین IP مقصد (${ip_fo}) وجود نداشته باشد.${RESET}"
            return 1
        fi
        ip link set "$dev" up
        ip addr replace "${ir_tun}/30" dev "$dev"
        sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
        if [[ "$mode" == "realip" ]]; then
            sysctl -w net.ipv4.conf.all.rp_filter=2 >/dev/null 2>&1 || true
            sysctl -w "net.ipv4.conf.${dev}.rp_filter=2" >/dev/null 2>&1 || true
        fi
        iptables -I INPUT 1 -s "$ip_fo" -p gre -m comment --comment "$tag" -j ACCEPT 2>/dev/null || true
        iptables -I FORWARD 1 -i "$dev" -m comment --comment "$tag" -j ACCEPT 2>/dev/null || true
        iptables -I FORWARD 1 -o "$dev" -m comment --comment "$tag" -j ACCEPT 2>/dev/null || true
    else
        bind_ip=$(get_bind_ip_for "$ip_ir" "$ip_fo")
        echo -e "${CYAN}  [*] Starting FOREIGN GRE ${dev} (${fo_tun}/30 ➔ ${ip_ir})...${RESET}"
        if ! ip tunnel add "$dev" mode gre local "$bind_ip" remote "$ip_ir" ttl 255; then
            echo -e "${RED}  ✗ خطا در ساخت ${dev}! بررسی کن تانل دیگری دقیقاً با همین IP ایران (${ip_ir}) وجود نداشته باشد.${RESET}"
            return 1
        fi
        ip link set "$dev" up
        ip addr replace "${fo_tun}/30" dev "$dev"
        iptables -I INPUT 1 -s "$ip_ir" -p gre -m comment --comment "$tag" -j ACCEPT 2>/dev/null || true
        iptables -I FORWARD 1 -i "$dev" -m comment --comment "$tag" -j ACCEPT 2>/dev/null || true
        iptables -I FORWARD 1 -o "$dev" -m comment --comment "$tag" -j ACCEPT 2>/dev/null || true

        # Drop external ICMP while keeping internal tunnel ping working
        iptables -C INPUT ! -i neco-+ -p icmp -m comment --comment "neco-icmp-drop" -j DROP 2>/dev/null || \
            iptables -A INPUT ! -i neco-+ -p icmp -m comment --comment "neco-icmp-drop" -j DROP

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
    local id role ip_ir ip_fo ports ssh mode subnet

    # Pass 1: Bypass GRE transport packets FIRST
    while IFS='|' read -r id role ip_ir ip_fo ports ssh mode subnet; do
        [[ -z "$id" || "$id" == \#* ]] && continue
        if [[ "$role" == "iran" ]]; then
            has_iran=1
            iptables -t nat -I PREROUTING 1 -s "$ip_fo" -p gre -m comment --comment "neco-nat-bypass-${id}" -j RETURN
        else
            has_foreign=1
        fi
    done < "$CONF_FILE"

    if [[ "$has_foreign" == "0" ]]; then
        del_rules_by_tag "neco-icmp-drop" "exact"
    fi

    if [[ "$has_iran" == "1" ]]; then
        sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true

        # Pass 2: Protect SSH ports
        local all_ssh=() sp
        while IFS='|' read -r id role ip_ir ip_fo ports ssh mode subnet; do
            [[ -z "$id" || "$id" == \#* || "$role" != "iran" ]] && continue
            while read -r sp; do [[ -n "$sp" ]] && all_ssh+=("$sp"); done < <(get_protected_ssh_ports "${ssh:-22}")
        done < "$CONF_FILE"
        printf '%s\n' "${all_ssh[@]}" | sort -un | while read -r sp; do
            [[ -n "$sp" ]] && iptables -t nat -A PREROUTING ! -i neco-+ -p tcp --dport "$sp" -m comment --comment "neco-nat-ssh" -j RETURN
        done

        # Pass 3: Specific ports FIRST
        while IFS='|' read -r id role ip_ir ip_fo ports ssh mode subnet; do
            [[ -z "$id" || "$id" == \#* || "$role" != "iran" ]] && continue
            subnet=$(resolve_subnet "$id" "$subnet")
            local fo_tun="${subnet}.1"
            if [[ "$ports" != "all" && -n "$ports" && "$ports" != "-" ]]; then
                local arr p
                IFS=',' read -ra arr <<< "${ports// /}"
                for p in "${arr[@]}"; do
                    [[ -z "$p" ]] && continue
                    iptables -t nat -A PREROUTING ! -i neco-+ -p tcp --dport "$p" -m comment --comment "neco-nat-dnat-${id}" -j DNAT --to-destination "$fo_tun"
                    iptables -t nat -A PREROUTING ! -i neco-+ -p udp --dport "$p" -m comment --comment "neco-nat-dnat-${id}" -j DNAT --to-destination "$fo_tun"
                done
            fi
        done < "$CONF_FILE"

        # Pass 4: Catch-all (all) tunnels LAST
        while IFS='|' read -r id role ip_ir ip_fo ports ssh mode subnet; do
            [[ -z "$id" || "$id" == \#* || "$role" != "iran" ]] && continue
            subnet=$(resolve_subnet "$id" "$subnet")
            local fo_tun="${subnet}.1"
            if [[ "$ports" == "all" || -z "$ports" ]]; then
                iptables -t nat -A PREROUTING ! -i neco-+ -m comment --comment "neco-nat-all-${id}" -j DNAT --to-destination "$fo_tun"
            fi
        done < "$CONF_FILE"

        # Pass 5: Scoped MASQUERADE per tunnel when mode=masquerade
        while IFS='|' read -r id role ip_ir ip_fo ports ssh mode subnet; do
            [[ -z "$id" || "$id" == \#* || "$role" != "iran" ]] && continue
            if [[ "${mode:-masquerade}" == "masquerade" ]]; then
                iptables -t nat -A POSTROUTING -o "neco-${id}" -m comment --comment "neco-nat-masq-${id}" -j MASQUERADE
            fi
        done < "$CONF_FILE"
    fi
}

apply_all() {
    local id role ip_ir ip_fo ports ssh mode subnet ok=0
    while IFS='|' read -r id role ip_ir ip_fo ports ssh mode subnet; do
        [[ -z "$id" || "$id" == \#* ]] && continue
        subnet=$(resolve_subnet "$id" "$subnet")
        start_tunnel_runtime "$id" "$role" "$ip_ir" "$ip_fo" "$ports" "$ssh" "$mode" "$subnet" && ok=$((ok + 1))
    done < "$CONF_FILE"
    rebuild_nat
    echo -e "${GREEN}${BOLD}  ✓ همه‌چیز اعمال شد (${ok} تانل فعال).${RESET}"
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

# ───────── Quick Auto-Join CLI Mode (--quick) ─────────

run_quick_mode() {
    local q_id="" q_role="" q_ir="" q_fo="" q_ports="" q_ssh="22" q_mode="masquerade" q_sub="" q_force=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --id)      q_id=$(sanitize "${2:-}"); shift 2 ;;
            --role)    q_role=$(sanitize "${2:-}"); shift 2 ;;
            --iran)    q_ir=$(sanitize "${2:-}"); shift 2 ;;
            --foreign) q_fo=$(sanitize "${2:-}"); shift 2 ;;
            --subnet)  q_sub=$(sanitize "${2:-}"); shift 2 ;;
            --ports)   q_ports=$(sanitize "${2:-}"); shift 2 ;;
            --ssh)     q_ssh=$(sanitize "${2:-}"); shift 2 ;;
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
    if [[ -n "$q_sub" ]]; then
        if ! valid_subnet_prefix "$q_sub"; then
            echo -e "${RED}  ✗ Invalid --subnet (expected e.g. 10.142.83).${RESET}"; exit 1
        fi
    else
        q_sub=$(resolve_subnet "$q_id" "")
    fi

    [[ "$q_mode" != "realip" ]] && q_mode="masquerade"
    if [[ "$q_role" == "iran" ]]; then
        q_ports="${q_ports:-all}"
        if ! valid_ports_spec "$q_ports"; then
            echo -e "${RED}  ✗ Invalid --ports format.${RESET}"; exit 1
        fi
    else
        q_ports="-"
    fi

    # Protect against accidental ID overwrite in Many-IRAN -> 1-FOREIGN
    if grep -q "^${q_id}|" "$CONF_FILE" && [[ "$q_force" == "0" ]]; then
        local ex_row ex_id ex_role ex_ir ex_fo ex_rest
        ex_row=$(grep "^${q_id}|" "$CONF_FILE" | head -n1)
        IFS='|' read -r ex_id ex_role ex_ir ex_fo ex_rest <<< "$ex_row"
        if [[ "$ex_ir" != "$q_ir" || "$ex_fo" != "$q_fo" ]]; then
            echo -e "${YELLOW}  [!] هشدار: تانل #${q_id} قبلاً با آی‌پی دیگری ثبت شده (${ex_ir} ⇄ ${ex_fo}).${RESET}"
            echo -e "${YELLOW}      اگر چند سرور ایران را به یک خارج وصل می‌کنی، روی سرور ایران جدید ID متفاوتی (مثلاً $((q_id + 1))) بساز.${RESET}"
            if [[ -r /dev/tty ]]; then
                local ans=""
                read -p "  می‌خواهی تانل #${q_id} را با اطلاعات جدید جایگزین کنی؟ [y/N]: " ans </dev/tty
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
    save_tunnel_row "$q_id" "$q_role" "$q_ir" "$q_fo" "$q_ports" "$q_ssh" "$q_mode" "$q_sub"
    start_tunnel_runtime "$q_id" "$q_role" "$q_ir" "$q_fo" "$q_ports" "$q_ssh" "$q_mode" "$q_sub" || exit 1
    rebuild_nat

    local peer_tun="${q_sub}.1"
    [[ "$q_role" == "foreign" ]] && peer_tun="${q_sub}.2"

    echo ""
    echo -e "${GREEN}${BOLD}  ✓ تانل #${q_id} (${q_role^^} • neco-${q_id} • ${q_sub}.0/30) با موفقیت نصب و راه‌اندازی شد!${RESET}"
    echo -e "${DIM}  [*] تست پینگ به سمت مقابل (${peer_tun})...${RESET}"
    if ping -c 3 -W 2 "$peer_tun"; then
        echo -e "\n${GREEN}${BOLD}  ✓ اتصال بین ایران و خارج کاملاً برقرار است!${RESET}"
    else
        echo -e "\n${YELLOW}  [!] تانل ساخته شد ولی هنوز پاسخ پینگ نیامد (مطمئن شو سمت مقابل فعال و GRE در فایروال باز است).${RESET}"
    fi
    echo -e "${DIM}  برای مدیریت بعدی فقط دستور neco-gre را بزن.${RESET}"
    exit 0
}

# ───────── Interactive Menu Actions ─────────

add_tunnel() {
    section_header "Add New Tunnel" "ساخت تانل جدید Plain GRE + آی‌پی لوکال رندوم تمیز + لینک سرور مقابل"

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

    read -p "  1) Tunnel ID [1-224, پیشنهادی: ${next_id}]: " TUN_ID
    TUN_ID=$(sanitize "${TUN_ID:-$next_id}")
    if ! [[ "$TUN_ID" =~ ^[1-9][0-9]*$ ]] || (( TUN_ID > 224 )); then
        echo -e "${RED}  ✗ شناسه تانل باید بین 1 تا 224 باشد.${RESET}"; return
    fi
    if grep -q "^${TUN_ID}|" "$CONF_FILE"; then
        echo -e "${RED}  ✗ این ID قبلاً روی این سرور ثبت شده است.${RESET}"; return
    fi

    echo ""
    echo -e "  ${BOLD}2) موقعیت این سرور (Server Location):${RESET}"
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}IRAN${RESET}    ${DIM}(سرور ایران)${RESET}"
    echo -e "   ${YELLOW}${BOLD}2${RESET} ▸ ${BOLD}FOREIGN${RESET} ${DIM}(سرور خارج)${RESET}"
    read -p "  Select [1-2]: " LOC
    local ROLE=""
    [[ "$LOC" == "1" ]] && ROLE="iran"
    [[ "$LOC" == "2" ]] && ROLE="foreign"
    [[ -z "$ROLE" ]] && { echo -e "${RED}  ✗ انتخاب نامعتبر.${RESET}"; return; }

    local my_ip def_ir="" def_fo=""
    my_ip=$(detect_public_ip)
    [[ "$ROLE" == "iran" ]] && def_ir="$my_ip" || def_fo="$my_ip"

    echo ""
    if [[ -n "$def_ir" ]]; then
        read -p "  3) IRAN Server IP [پیش‌فرض: ${def_ir}]: " IP_IR
        IP_IR=$(sanitize "${IP_IR:-$def_ir}")
    else
        read -p "  3) IRAN Server IP: " IP_IR
        IP_IR=$(sanitize "$IP_IR")
    fi

    if [[ -n "$def_fo" ]]; then
        read -p "  4) FOREIGN Server IP [پیش‌فرض: ${def_fo}]: " IP_FO
        IP_FO=$(sanitize "${IP_FO:-$def_fo}")
    else
        read -p "  4) FOREIGN Server IP: " IP_FO
        IP_FO=$(sanitize "$IP_FO")
    fi

    [[ -z "$IP_IR" || -z "$IP_FO" ]] && { echo -e "${RED}  ✗ آی‌پی‌ها نباید خالی باشند.${RESET}"; return; }

    local def_sub SUBNET
    def_sub=$(gen_random_subnet)
    echo ""
    read -p "  5) Local Subnet [رندوم تمیز: ${def_sub} => ${def_sub}.0/30 | Enter = تایید]: " IN_SUB
    SUBNET=$(sanitize "${IN_SUB:-$def_sub}")
    if ! valid_subnet_prefix "$SUBNET"; then
        echo -e "${RED}  ✗ فرمت ساب‌نت نامعتبر است (مثال درست: 10.142.83).${RESET}"; return
    fi

    echo ""
    echo -e "  ${BOLD}6) فوروارد مود (Forward Mode):${RESET}"
    echo -e "   ${GREEN}${BOLD}1${RESET} ▸ ${BOLD}Masquerade${RESET} ${DIM}• پیش‌فرض (ساده و پایدار)${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}Real IP${RESET}    ${DIM}• حفظ آی‌پی واقعی کاربر (سازگار با چند ایران به یک خارج)${RESET}"
    read -p "  Select [1-2, default: 1]: " M_OPT
    local MODE="masquerade"
    [[ "$M_OPT" == "2" ]] && MODE="realip"

    local PORTS="-" SSH_PORT="22"
    if [[ "$ROLE" == "iran" ]]; then
        local existing_ir_tuns
        existing_ir_tuns=$(awk -F'|' '$2=="iran"{c++} END{print c+0}' "$CONF_FILE")
        echo ""
        if (( existing_ir_tuns > 0 )); then
            echo -e "  ${YELLOW}نکته (1 ایران ➔ چند خارج): پورت‌های تانل‌های قبلی روی این سرور:${RESET}"
            awk -F'|' '$2=="iran"{printf "    • Tunnel #%s (%s) => Ports: %s\n", $1, $4, $5}' "$CONF_FILE"
            echo -e "  ${DIM}برای خارج جدید پورت یا رنج جداگانه بده (مثلاً: 8443,2083 یا 20000:25000).${RESET}"
        fi
        read -p "  7) پورت‌های فوروارد (مثال: 443,8443 یا 10000:20000 یا all) [default: all]: " IN_P
        PORTS=$(sanitize "${IN_P:-all}")
        if ! valid_ports_spec "$PORTS"; then
            echo -e "${RED}  ✗ فرمت پورت نامعتبر است.${RESET}"; return
        fi
        local det_ssh
        det_ssh=$(get_protected_ssh_ports "22" | tail -n1)
        read -p "  8) پورت SSH برای محافظت [default: ${det_ssh}]: " IN_SSH
        SSH_PORT=$(sanitize "${IN_SSH:-$det_ssh}")
    fi

    save_tunnel_row "$TUN_ID" "$ROLE" "$IP_IR" "$IP_FO" "$PORTS" "$SSH_PORT" "$MODE" "$SUBNET"
    if ! start_tunnel_runtime "$TUN_ID" "$ROLE" "$IP_IR" "$IP_FO" "$PORTS" "$SSH_PORT" "$MODE" "$SUBNET"; then
        local tmp
        tmp=$(mktemp) && awk -F'|' -v id="$TUN_ID" '$1 != id' "$CONF_FILE" > "$tmp" && mv -f "$tmp" "$CONF_FILE"
        return
    fi
    rebuild_nat
    echo -e "${GREEN}${BOLD}  ✓ تانل neco-${TUN_ID} با ساب‌نت رندوم ${SUBNET}.0/30 فعال شد!${RESET}"

    print_peer_setup_cmd "$TUN_ID" "$ROLE" "$IP_IR" "$IP_FO" "$MODE" "$SUBNET" 0
}

list_tunnels() {
    section_header "Tunnel List" "لیست تانل‌های ثبت‌شده روی این سرور"
    if [[ ! -s "$CONF_FILE" ]]; then
        echo -e "${YELLOW}  [!] هیچ تانلی ثبت نشده است.${RESET}"
        return 1
    fi

    local id role ip_ir ip_fo ports ssh mode subnet st count=0
    while IFS='|' read -r id role ip_ir ip_fo ports ssh mode subnet; do
        [[ -z "$id" || "$id" == \#* ]] && continue
        subnet=$(resolve_subnet "$id" "$subnet")
        ip link show "neco-${id}" >/dev/null 2>&1 && st="${GREEN}● UP${RESET}" || st="${RED}○ DOWN${RESET}"
        echo -e "  ${CYAN}╭─${RESET} ${BOLD}Tunnel #${id}${RESET} ${DIM}(neco-${id})${RESET}  |  ${YELLOW}${role^^}${RESET}  |  ${st}"
        echo -e "  ${CYAN}│${RESET}  Public: ${ip_ir} ⇄ ${ip_fo}"
        echo -e "  ${CYAN}│${RESET}  Local : ${CYAN}${subnet}.0/30${RESET} ${DIM}(IR: ${subnet}.2 ⇄ FO: ${subnet}.1)${RESET}"
        echo -e "  ${CYAN}│${RESET}  Mode  : ${GREEN}${mode}${RESET}  ${DIM}|  Ports: ${ports}  |  SSH: ${ssh}${RESET}"
        echo -e "  ${CYAN}╰──────────────────────────────────────────────────────${RESET}"
        count=$((count + 1))
    done < "$CONF_FILE"
    (( count > 0 )) && return 0 || return 1
}

show_peer_cmd_menu() {
    list_tunnels || return
    read -p "  Enter Tunnel ID to generate Peer Setup Link: " TID
    TID=$(sanitize "$TID")
    if ! grep -q "^${TID}|" "$CONF_FILE"; then
        echo -e "${RED}  ✗ تانل پیدا نشد.${RESET}"; return
    fi
    local id role ip_ir ip_fo ports ssh mode subnet
    IFS='|' read -r id role ip_ir ip_fo ports ssh mode subnet <<< "$(grep "^${TID}|" "$CONF_FILE" | head -n1)"
    subnet=$(resolve_subnet "$id" "$subnet")
    print_peer_setup_cmd "$id" "$role" "$ip_ir" "$ip_fo" "$mode" "$subnet" 0
}

bulk_update() {
    section_header "Bulk Update" "تغییر دسته‌ای IP سرور ایران/خارج، Forward Mode و آی‌پی لوکال رندوم"
    [[ ! -s "$CONF_FILE" ]] && { echo -e "${YELLOW}  [!] هیچ تانلی برای آپدیت وجود ندارد.${RESET}"; return; }

    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Change IRAN IP (All)${RESET}         ${DIM}• تغییر IP سرور ایران روی همه تانل‌ها${RESET}"
    echo -e "   ${YELLOW}${BOLD}2${RESET} ▸ ${BOLD}Change FOREIGN IP (All)${RESET}      ${DIM}• تغییر IP سرور خارج روی همه تانل‌ها${RESET}"
    echo -e "   ${GREEN}${BOLD}3${RESET} ▸ ${BOLD}Change Forward Mode (All)${RESET}    ${DIM}• تغییر دسته‌ای masquerade / realip${RESET}"
    echo -e "   ${MAGENTA}${BOLD}4${RESET} ▸ ${BOLD}Randomize Local IPs (All)${RESET}    ${DIM}• تخصیص آی‌پی لوکال رندوم جدید به همه تانل‌ها${RESET}"
    echo -e "   ${BLUE}${BOLD}5${RESET} ▸ ${BOLD}Rebuild All Tunnels${RESET}          ${DIM}• ری‌استارت و اعمال مجدد همه تانل‌ها${RESET}"
    echo -e "   ${DIM}${BOLD}0${RESET} ▸ ${DIM}Back${RESET}"
    read -p "  Select [0-5]: " B_OPT

    local new_val="" show_cmds=0
    case "$B_OPT" in
        1)
            read -p "  New IRAN IP for ALL tunnels: " new_val
            new_val=$(sanitize "$new_val")
            [[ -z "$new_val" ]] && return
            show_cmds=1
            ;;
        2)
            read -p "  New FOREIGN IP for ALL tunnels: " new_val
            new_val=$(sanitize "$new_val")
            [[ -z "$new_val" ]] && return
            show_cmds=1
            ;;
        3)
            echo -e "   ${GREEN}1${RESET} ▸ masquerade   ${CYAN}2${RESET} ▸ realip"
            read -p "  New Forward Mode [1-2]: " NM_OPT
            [[ "$NM_OPT" == "1" ]] && new_val="masquerade"
            [[ "$NM_OPT" == "2" ]] && new_val="realip"
            [[ -z "$new_val" ]] && return
            show_cmds=1
            ;;
        4)
            show_cmds=1
            ;;
        5)
            apply_all
            return
            ;;
        *) return ;;
    esac

    local tmp id role ip_ir ip_fo ports ssh mode subnet
    tmp=$(mktemp) || return
    while IFS='|' read -r id role ip_ir ip_fo ports ssh mode subnet; do
        [[ -z "$id" ]] && continue
        if [[ "$id" == \#* ]]; then
            printf '%s\n' "$id" >> "$tmp"
            continue
        fi
        subnet=$(resolve_subnet "$id" "$subnet")
        case "$B_OPT" in
            1) ip_ir="$new_val" ;;
            2) ip_fo="$new_val" ;;
            3) mode="$new_val" ;;
            4) subnet=$(gen_random_subnet "$tmp") ;;
        esac
        printf '%s|%s|%s|%s|%s|%s|%s|%s\n' "$id" "$role" "$ip_ir" "$ip_fo" "$ports" "$ssh" "$mode" "$subnet" >> "$tmp"
    done < "$CONF_FILE"
    mv -f "$tmp" "$CONF_FILE" || { rm -f "$tmp"; return; }

    apply_all

    if [[ "$show_cmds" == "1" ]]; then
        echo ""
        read -p "  دستورهای آپدیت خودکار برای سرور(های) مقابل نمایش داده شوند؟ [Y/n]: " SC
        if [[ "$SC" != "n" && "$SC" != "N" ]]; then
            while IFS='|' read -r id role ip_ir ip_fo ports ssh mode subnet; do
                [[ -z "$id" || "$id" == \#* ]] && continue
                subnet=$(resolve_subnet "$id" "$subnet")
                print_peer_setup_cmd "$id" "$role" "$ip_ir" "$ip_fo" "$mode" "$subnet" 1
            done < "$CONF_FILE"
        fi
    fi
}

edit_single_tunnel() {
    list_tunnels || return
    read -p "  Enter Tunnel ID to edit: " TID
    TID=$(sanitize "$TID")
    if ! grep -q "^${TID}|" "$CONF_FILE"; then
        echo -e "${RED}  ✗ تانل پیدا نشد.${RESET}"; return
    fi

    local id role ip_ir ip_fo ports ssh mode subnet
    IFS='|' read -r id role ip_ir ip_fo ports ssh mode subnet <<< "$(grep "^${TID}|" "$CONF_FILE" | head -n1)"
    subnet=$(resolve_subnet "$id" "$subnet")

    echo ""
    read -p "  New IRAN IP [current: ${ip_ir}]: " n_ir
    read -p "  New FOREIGN IP [current: ${ip_fo}]: " n_fo
    read -p "  New Local Subnet [current: ${subnet} | type 'r' for random]: " n_sub
    echo -e "   ${GREEN}1${RESET} ▸ masquerade   ${CYAN}2${RESET} ▸ realip   ${DIM}(Enter = بدون تغییر: ${mode})${RESET}"
    read -p "  Forward Mode: " n_m
    local n_ports="$ports" n_ssh="$ssh"
    if [[ "$role" == "iran" ]]; then
        read -p "  New Ports [current: ${ports}]: " np
        n_ports=$(sanitize "${np:-$ports}")
        if ! valid_ports_spec "$n_ports"; then
            echo -e "${RED}  ✗ فرمت پورت نامعتبر است.${RESET}"; return
        fi
        read -p "  New SSH Port [current: ${ssh}]: " ns
        n_ssh=$(sanitize "${ns:-$ssh}")
    fi

    ip_ir=$(sanitize "${n_ir:-$ip_ir}")
    ip_fo=$(sanitize "${n_fo:-$ip_fo}")
    n_sub=$(sanitize "$n_sub")
    if [[ "$n_sub" == "r" || "$n_sub" == "R" ]]; then
        subnet=$(gen_random_subnet)
    elif [[ -n "$n_sub" ]]; then
        if ! valid_subnet_prefix "$n_sub"; then
            echo -e "${RED}  ✗ فرمت ساب‌نت نامعتبر است.${RESET}"; return
        fi
        subnet="$n_sub"
    fi
    [[ "$n_m" == "1" ]] && mode="masquerade"
    [[ "$n_m" == "2" ]] && mode="realip"

    save_tunnel_row "$id" "$role" "$ip_ir" "$ip_fo" "$n_ports" "$n_ssh" "$mode" "$subnet"
    start_tunnel_runtime "$id" "$role" "$ip_ir" "$ip_fo" "$n_ports" "$n_ssh" "$mode" "$subnet"
    rebuild_nat
    echo -e "${GREEN}  ✓ تانل #${id} ویرایش و مجدداً اعمال شد (${subnet}.0/30).${RESET}"
    print_peer_setup_cmd "$id" "$role" "$ip_ir" "$ip_fo" "$mode" "$subnet" 1
}

test_tunnel() {
    list_tunnels || return
    read -p "  Enter Tunnel ID to ping: " TID
    TID=$(sanitize "$TID")
    if ! grep -q "^${TID}|" "$CONF_FILE"; then
        echo -e "${RED}  ✗ تانل پیدا نشد.${RESET}"; return
    fi
    local id role ip_ir ip_fo ports ssh mode subnet peer_ip
    IFS='|' read -r id role ip_ir ip_fo ports ssh mode subnet <<< "$(grep "^${TID}|" "$CONF_FILE" | head -n1)"
    subnet=$(resolve_subnet "$id" "$subnet")
    peer_ip="${subnet}.1"
    [[ "$role" == "foreign" ]] && peer_ip="${subnet}.2"

    echo -e "${CYAN}  [*] Pinging ${peer_ip} via neco-${TID}...${RESET}"
    ping -c 3 -W 2 "$peer_ip" && echo -e "\n${GREEN}${BOLD}  ✓ اتصال برقرار است!${RESET}" || echo -e "\n${RED}${BOLD}  ✗ پاسخی دریافت نشد.${RESET}"
}

delete_tunnel() {
    list_tunnels || return
    read -p "  Enter Tunnel ID or 'all': " DID
    DID=$(sanitize "$DID")
    if [[ "$DID" == "all" ]]; then
        read -p "  همه تانل‌ها حذف شوند؟ [y/N]: " CONF
        [[ "$CONF" != "y" && "$CONF" != "Y" ]] && return
        local id rest
        while IFS='|' read -r id rest; do
            [[ -n "$id" && "$id" != \#* ]] && stop_tunnel_runtime "$id"
        done < "$CONF_FILE"
        : > "$CONF_FILE"
        rebuild_nat
        echo -e "${GREEN}  ✓ همه تانل‌ها حذف شدند.${RESET}"
    elif grep -q "^${DID}|" "$CONF_FILE"; then
        stop_tunnel_runtime "$DID"
        local tmp
        tmp=$(mktemp)
        awk -F'|' -v id="$DID" '$1 != id' "$CONF_FILE" > "$tmp" && mv -f "$tmp" "$CONF_FILE"
        rebuild_nat
        echo -e "${GREEN}  ✓ تانل #${DID} حذف شد.${RESET}"
    else
        echo -e "${RED}  ✗ تانل پیدا نشد.${RESET}"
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
esac

setup_persistence

while true; do
    show_banner
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Add New Tunnel${RESET}          ${DIM}• ساخت تانل جدید + ساب‌نت رندوم + لینک سرور مقابل${RESET}"
    echo -e "   ${GREEN}${BOLD}2${RESET} ▸ ${BOLD}Bulk Update${RESET}             ${DIM}• تغییر دسته‌ای IP ایران/خارج، مود و آی‌پی لوکال${RESET}"
    echo -e "   ${MAGENTA}${BOLD}3${RESET} ▸ ${BOLD}Peer Setup Link${RESET}         ${DIM}• دریافت مجدد دستور نصب تک‌خطی سرور مقابل${RESET}"
    echo -e "   ${CYAN}${BOLD}4${RESET} ▸ ${BOLD}Edit Single Tunnel${RESET}      ${DIM}• ویرایش تکی یک تانل (IP، لوکال، پورت، مود)${RESET}"
    echo -e "   ${BLUE}${BOLD}5${RESET} ▸ ${BOLD}List Tunnels${RESET}            ${DIM}• نمایش لیست و وضعیت تانل‌ها${RESET}"
    echo -e "   ${YELLOW}${BOLD}6${RESET} ▸ ${BOLD}Ping / Test Tunnel${RESET}      ${DIM}• تست اتصال داخل تانل${RESET}"
    echo -e "   ${RED}${BOLD}7${RESET} ▸ ${BOLD}Delete Tunnel${RESET}           ${DIM}• حذف تکی یا همگانی${RESET}"
    echo -e "   ${DIM}${BOLD}0${RESET} ▸ ${DIM}Exit${RESET}"
    echo -e "${DIM}  ──────────────────────────────────────────────────────${RESET}"
    read -p "  Select [0-7]: " CH
    case "$CH" in
        1) add_tunnel ;;
        2) bulk_update ;;
        3) show_peer_cmd_menu ;;
        4) edit_single_tunnel ;;
        5) list_tunnels ;;
        6) test_tunnel ;;
        7) delete_tunnel ;;
        0) exit 0 ;;
        *) echo -e "${RED}  ✗ گزینه نامعتبر.${RESET}" ;;
    esac
    echo ""
done
NECO_EOF

chmod +x "$BIN_PATH"

if [[ $# -gt 0 ]]; then
    exec "$BIN_PATH" "$@"
else
    echo "[+] NECO Multi-Tunnel GRE Manager installed!"
    exec "$BIN_PATH"
fi

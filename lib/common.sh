#!/bin/bash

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

CONFIG_DIR="/etc/neco-gre"
CONFIG_FILE="$CONFIG_DIR/tunnels.conf"
RATIO_CONF="$CONFIG_DIR/ratio.conf"
RATIO_STATS="/run/neco-ratio.stats"
BIN_PATH="/usr/local/bin/neco-gre"
TCP_BIN="/usr/local/sbin/neco-tcp"
KCP_BIN="/usr/local/sbin/neco-kcp"
STEALTH_BIN="/usr/local/sbin/neco-stealth"
ICMP_BIN="/usr/local/sbin/neco-icmp"
RATIO_BIN="/usr/local/sbin/neco-ratio.py"
SERVICE_FILE="/etc/systemd/system/neco-gre.service"
RATIO_SERVICE="/etc/systemd/system/neco-ratio.service"
LIMITS_SYSCTL="/etc/sysctl.d/99-neco-limits.conf"

mkdir -p "$CONFIG_DIR" /etc/sysctl.d
touch "$CONFIG_FILE"

get_extra_val() {
    local extra="$1" key="$2" def="${3:-}"
    local val
    val=$(awk -v s="$extra" -v k="$key" 'BEGIN{
        n=split(s, a, ";");
        for(i=1;i<=n;i++){
            p=index(a[i], "=");
            if(p>0 && substr(a[i],1,p-1)==k){ print substr(a[i],p+1); exit; }
        }
    }')
    echo "${val:-$def}"
}

gen_token() {
    local seed="${1:-neco}:$(date +%s%N 2>/dev/null || echo $$):$RANDOM"
    printf '%s' "$seed" | cksum | awk '{printf "%08x", $1}'
}

human_bytes() {
    awk -v b="${1:-0}" 'BEGIN{
        if (b >= 1073741824) printf "%.2f GB", b/1073741824;
        else if (b >= 1048576) printf "%.2f MB", b/1048576;
        else if (b >= 1024) printf "%.1f KB", b/1024;
        else printf "%d B", b;
    }'
}

get_subnet_octet() {
    local tid="$1"
    [[ "$tid" =~ ^[0-9]+$ ]] || tid=1
    echo $((29 + tid))
}

get_bind_ip_for() {
    local d
    d=$(ip -4 route get "$1" 2>/dev/null | sed -n 's/.* src \([^ ]*\).*/\1/p' | head -n1)
    echo "${d:-$2}"
}

section_header() {
    local title="$1" fa_sub="$2"
    echo ""
    echo -e "${MAGENTA}${BOLD}  ◈ ${title}${RESET}"
    [[ -n "$fa_sub" ]] && echo -e "${DIM}    ${fa_sub}${RESET}"
    echo -e "${DIM}  ────────────────────────────────────────────────${RESET}"
}

is_tunnel_active() {
    local id="$1" dir="$2"
    if [[ "$dir" == "reverse" ]]; then
        systemctl is-active --quiet "neco-rev-${id}.service" 2>/dev/null
    else
        ip link show "neco-${id}" >/dev/null 2>&1
    fi
}

show_banner() {
    local total_tuns=0 active_tuns=0 id dir proto role peer tport ports ssh tok extra
    while IFS='|' read -r id dir proto role peer tport ports ssh tok extra; do
        [[ -z "$id" || "$id" == \#* ]] && continue
        total_tuns=$((total_tuns + 1))
        is_tunnel_active "$id" "$dir" && active_tuns=$((active_tuns + 1))
    done < "$CONFIG_FILE"

    local rbadge
    rbadge=$(get_ratio_banner_badge)

    echo -e "${CYAN}${BOLD}"
    echo "  ╭────────────────────────────────────────────────────"
    echo "  │  ⚡ NECO TUNNEL MANAGER (Modular v2.5)"
    echo "  │  ${DIM}Rev: TCP/WS/KCP/POOL/STEALTH | Dir: GRE/FOU/ICMP${RESET}${CYAN}${BOLD}"
    echo "  ├────────────────────────────────────────────────────"
    echo -e "  │  ${GREEN}● Active: ${active_tuns}/${total_tuns}${RESET}  ${DIM}|${RESET}  ${rbadge}  ${DIM}|${RESET}  ${BLUE}Auto-Reboot: ON${RESET}${CYAN}${BOLD}"
    echo "  ╰────────────────────────────────────────────────────"
    echo -e "${RESET}"
}

apply_kernel_limits() {
    modprobe tcp_bbr 2>/dev/null || true
    cat << 'EOF' > "$LIMITS_SYSCTL"
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 250000
net.ipv4.tcp_max_syn_backlog = 65535
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 262144 16777216
net.ipv4.tcp_wmem = 4096 262144 16777216
net.ipv4.ip_local_port_range = 1024 65535
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_notsent_lowat = 131072
net.netfilter.nf_conntrack_max = 524288
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
    sysctl -p "$LIMITS_SYSCTL" >/dev/null 2>&1 || true
}

get_protected_ssh_ports() {
    local user_ssh="${1:-22}" active_ssh=""
    [[ -n "${SSH_CONNECTION:-}" ]] && active_ssh=$(echo "$SSH_CONNECTION" | awk '{print $4}')
    {
        echo "22"
        echo "$user_ssh"
        [[ -n "$active_ssh" ]] && echo "$active_ssh"
        sshd -T 2>/dev/null | awk '/^port /{print $2}'
    } | grep -E '^[0-9]+$' | sort -un
}

delete_rules_by_tag() {
    local tag="$1" mode="${2:-exact}"
    local tbl chain line del_cmd
    for tbl in raw mangle nat filter; do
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

flush_peer_conntrack() {
    local ip1="$1" ip2="$2"
    if command -v conntrack >/dev/null 2>&1; then
        [[ -n "$ip1" && "$ip1" != "any" ]] && { conntrack -D -s "$ip1" >/dev/null 2>&1 || true; conntrack -D -d "$ip1" >/dev/null 2>&1 || true; }
        [[ -n "$ip2" && "$ip2" != "any" ]] && { conntrack -D -s "$ip2" >/dev/null 2>&1 || true; conntrack -D -d "$ip2" >/dev/null 2>&1 || true; }
        conntrack -D -p gre >/dev/null 2>&1 || true
    fi
}

stop_tunnel_runtime() {
    local id="$1"
    [[ -z "$id" ]] && return 0

    local svc
    for svc in "neco-rev-${id}.service" "neco-tcp-${id}.service" "neco-icmp-${id}.service"; do
        if [[ -f "/etc/systemd/system/${svc}" ]]; then
            systemctl stop "$svc" >/dev/null 2>&1 || true
            systemctl disable "$svc" >/dev/null 2>&1 || true
            rm -f "/etc/systemd/system/${svc}"
            systemctl daemon-reload >/dev/null 2>&1 || true
        fi
    done
    rm -f "/run/neco-rev-${id}.stats" "/run/neco-tcp-${id}.stats"

    delete_rules_by_tag "neco-tun-${id}" "exact"

    local TUN_NAME="neco-${id}"
    local octet=$(get_subnet_octet "$id")
    local FOREIGN_TUN_IP="132.168.${octet}.1"
    local TABLE_ID=$((1000 + id))
    local PORT_FILE="/run/neco-fou-${id}.port"

    ip link del "$TUN_NAME" 2>/dev/null || true
    ip tunnel del "$TUN_NAME" 2>/dev/null || true

    if [[ -f "$PORT_FILE" ]]; then
        local gp=$(cat "$PORT_FILE" 2>/dev/null)
        rm -f "$PORT_FILE"
        [[ -n "$gp" ]] && ip fou del port "$gp" 2>/dev/null || true
    fi

    ip rule del from "$FOREIGN_TUN_IP" table "$TABLE_ID" 2>/dev/null || true
    ip route flush table "$TABLE_ID" 2>/dev/null || true
}

rebuild_nat() {
    delete_rules_by_tag "neco-nat-" "prefix"

    local has_iran=0 has_masq=0
    local id dir proto role peer tport ports ssh tok extra

    # Pass 1: Bypass transport traffic FIRST
    while IFS='|' read -r id dir proto role peer tport ports ssh tok extra; do
        [[ -z "$id" || "$id" == \#* ]] && continue
        [[ "$role" != "iran" ]] && continue
        has_iran=1

        if [[ "$dir" == "reverse" ]]; then
            local ep=$((17600 + id))
            if [[ "$proto" == "kcpmux" ]]; then
                iptables -t nat -I PREROUTING 1 -p udp --dport "$tport" -m comment --comment "neco-nat-bypass-${id}" -j RETURN
            else
                iptables -t nat -I PREROUTING 1 -p tcp --dport "$tport" -m comment --comment "neco-nat-bypass-${id}" -j RETURN
            fi
            iptables -t nat -I PREROUTING 1 -p tcp --dport "$ep" -m comment --comment "neco-nat-bypass-${id}" -j RETURN
        else
            local ip_fo="${peer#*,}"
            if [[ "$proto" == "gre-fou" ]]; then
                iptables -t nat -I PREROUTING 1 -s "$ip_fo" -p udp --dport "$tport" -m comment --comment "neco-nat-bypass-${id}" -j RETURN
            elif [[ "$proto" == "icmp" ]]; then
                iptables -t nat -I PREROUTING 1 -s "$ip_fo" -p icmp -m comment --comment "neco-nat-bypass-${id}" -j RETURN
            else
                iptables -t nat -I PREROUTING 1 -s "$ip_fo" -p gre -m comment --comment "neco-nat-bypass-${id}" -j RETURN
            fi
        fi
    done < "$CONFIG_FILE"

    # Pass 2: Protect SSH ports
    if [[ "$has_iran" == "1" ]]; then
        local all_ssh=() sp
        while IFS='|' read -r id dir proto role peer tport ports ssh tok extra; do
            [[ -z "$id" || "$id" == \#* || "$role" != "iran" ]] && continue
            while read -r sp; do [[ -n "$sp" ]] && all_ssh+=("$sp"); done < <(get_protected_ssh_ports "${ssh:-22}")
        done < "$CONFIG_FILE"
        printf '%s\n' "${all_ssh[@]}" | sort -un | while read -r sp; do
            [[ -n "$sp" ]] && iptables -t nat -A PREROUTING ! -i neco-+ -p tcp --dport "$sp" -m comment --comment "neco-nat-ssh" -j RETURN
        done
    fi

    # Pass 3: Specific ports
    while IFS='|' read -r id dir proto role peer tport ports ssh tok extra; do
        [[ -z "$id" || "$id" == \#* || "$role" != "iran" ]] && continue
        [[ "$dir" == "direct" && "${tok:-masquerade}" == "masquerade" ]] && has_masq=1
        if [[ "$ports" != "all" && -n "$ports" && "$ports" != "-" ]]; then
            local PORT_ARR p
            IFS=',' read -ra PORT_ARR <<< "${ports// /}"
            if [[ "$dir" == "reverse" ]]; then
                local ep=$((17600 + id))
                for p in "${PORT_ARR[@]}"; do
                    [[ -z "$p" ]] && continue
                    iptables -t nat -A PREROUTING ! -i neco-+ -p tcp --dport "$p" -m comment --comment "neco-nat-dnat-${id}" -j REDIRECT --to-ports "$ep"
                done
            else
                local fo_tun="132.168.$(get_subnet_octet "$id").1"
                for p in "${PORT_ARR[@]}"; do
                    [[ -z "$p" ]] && continue
                    iptables -t nat -A PREROUTING ! -i neco-+ -p tcp --dport "$p" -m comment --comment "neco-nat-dnat-${id}" -j DNAT --to-destination "$fo_tun"
                    iptables -t nat -A PREROUTING ! -i neco-+ -p udp --dport "$p" -m comment --comment "neco-nat-dnat-${id}" -j DNAT --to-destination "$fo_tun"
                done
            fi
        fi
    done < "$CONFIG_FILE"

    # Pass 4: Catch-all ports
    while IFS='|' read -r id dir proto role peer tport ports ssh tok extra; do
        [[ -z "$id" || "$id" == \#* || "$role" != "iran" ]] && continue
        if [[ "$ports" == "all" || -z "$ports" ]]; then
            if [[ "$dir" == "reverse" ]]; then
                local ep=$((17600 + id))
                iptables -t nat -A PREROUTING ! -i neco-+ -p tcp -m comment --comment "neco-nat-all-${id}" -j REDIRECT --to-ports "$ep"
            else
                local fo_tun="132.168.$(get_subnet_octet "$id").1"
                iptables -t nat -A PREROUTING ! -i neco-+ -m comment --comment "neco-nat-all-${id}" -j DNAT --to-destination "$fo_tun"
            fi
        fi
    done < "$CONFIG_FILE"

    # Pass 5: Scoped MASQUERADE for Direct interfaces
    if [[ "$has_iran" == "1" ]]; then
        sysctl -w net.ipv4.ip_forward=1 >/dev/null
        if [[ "$has_masq" == "1" ]]; then
            while IFS='|' read -r id dir proto role peer tport ports ssh tok extra; do
                [[ -z "$id" || "$id" == \#* ]] && continue
                if [[ "$dir" == "direct" && "$role" == "iran" && "${tok:-masquerade}" == "masquerade" ]]; then
                    iptables -t nat -A POSTROUTING -o "neco-${id}" -m comment --comment "neco-nat-masq-${id}" -j MASQUERADE
                fi
            done < "$CONFIG_FILE"
        fi
    fi

    [[ -f "$RATIO_CONF" ]] && apply_ratio_firewall
}

apply_single_tunnel() {
    local id="$1" dir="$2" proto="$3" role="$4" peer="$5" tport="$6" tok="$7" extra="$8"
    if [[ "$dir" == "reverse" ]]; then
        start_reverse_tunnel "$id" "$proto" "$role" "$peer" "$tport" "$tok" "$extra"
    else
        start_direct_tunnel "$id" "$proto" "$role" "$peer" "$tport" "$tok" "$extra"
    fi
}

apply_all_tunnels() {
    local id dir proto role peer tport ports ssh tok extra
    rebuild_nat
    while IFS='|' read -r id dir proto role peer tport ports ssh tok extra; do
        [[ -z "$id" || "$id" == \#* ]] && continue
        apply_single_tunnel "$id" "$dir" "$proto" "$role" "$peer" "$tport" "$tok" "$extra"
    done < "$CONFIG_FILE"
    rebuild_nat
    echo -e "${GREEN}  ✓ All tunnels applied successfully.${RESET}"
}

setup_persistence() {
    if [[ -f "$BIN_PATH" ]] && command -v systemctl >/dev/null 2>&1; then
        cat <<EOT > "$SERVICE_FILE"
[Unit]
Description=Neco Tunnel Persistence Service
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$BIN_PATH --restore
RemainAfterExit=yes
KillMode=process
[Install]
WantedBy=multi-user.target
EOT
        systemctl daemon-reload >/dev/null 2>&1
        systemctl enable neco-gre.service >/dev/null 2>&1
    fi
}

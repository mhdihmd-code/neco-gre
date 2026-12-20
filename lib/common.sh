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
RTT_CONF_FILE="$CONFIG_DIR/10g-rtt.conf"
BIN_PATH="/usr/local/bin/neco-gre"
TCP_BIN="/usr/local/sbin/neco-tcp"
KCP_BIN="/usr/local/sbin/neco-kcp"
STEALTH_BIN="/usr/local/sbin/neco-stealth"
ICMP_BIN="/usr/local/sbin/neco-icmp"
SERVICE_FILE="/etc/systemd/system/neco-gre.service"
SYSCTL_10G_FILE="/etc/sysctl.d/99-z-neco-10g.conf"
LIMITS_SYSCTL="$SYSCTL_10G_FILE"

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

get_default_iface() {
    ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

build_rps_mask() {
    local cpus="${1:-1}"
    [[ "$cpus" =~ ^[0-9]+$ ]] || cpus=1
    (( cpus < 1 )) && cpus=1
    local full_chunks=$(( cpus / 32 ))
    local rem=$(( cpus % 32 ))
    local parts=() i
    if (( rem > 0 )); then
        parts+=("$(printf '%x' $(( (1 << rem) - 1 )))")
    fi
    for (( i = 0; i < full_chunks; i++ )); do
        parts+=("ffffffff")
    done
    local IFS=','
    echo "${parts[*]}"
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

    local tune_badge="${YELLOW}10G: Default${RESET}"
    if [[ -f "$SYSCTL_10G_FILE" ]]; then
        local _rtt="100"
        [[ -f "$RTT_CONF_FILE" ]] && _rtt=$(cat "$RTT_CONF_FILE" 2>/dev/null || echo "100")
        tune_badge="${GREEN}10G: <=${_rtt}ms${RESET}"
    fi

    echo -e "${CYAN}${BOLD}"
    echo "  ╭────────────────────────────────────────────────────"
    echo "  │  ⚡ NECO TUNNEL MANAGER (Modular v3.0 • 10G)"
    echo "  │  ${DIM}Rev: TCP/WS/KCP/POOL/STEALTH | Dir: GRE/FOU/ICMP${RESET}${CYAN}${BOLD}"
    echo "  ├────────────────────────────────────────────────────"
    echo -e "  │  ${GREEN}● Active: ${active_tuns}/${total_tuns}${RESET}  ${DIM}|${RESET}  ${tune_badge}  ${DIM}|${RESET}  ${BLUE}Auto-Reboot: ON${RESET}${CYAN}${BOLD}"
    echo "  ╰────────────────────────────────────────────────────"
    echo -e "${RESET}"
}

# ───────── 10G / 1000+ Online Kernel & NIC Tuning ─────────

apply_kernel_limits() {
    local rtt_prof="${1:-}"
    if [[ -z "$rtt_prof" ]]; then
        [[ -f "$RTT_CONF_FILE" ]] && rtt_prof=$(cat "$RTT_CONF_FILE" 2>/dev/null || echo "100") || rtt_prof="100"
    fi

    local sock_max=67108864 tcp_max=33554432
    if [[ "$rtt_prof" == "200" ]]; then
        sock_max=134217728
        tcp_max=67108864
    else
        rtt_prof="100"
    fi

    local ct_max=2097152 ct_buckets=524288
    mkdir -p "$CONFIG_DIR" /etc/sysctl.d /etc/modules-load.d /etc/modprobe.d

    cat << 'MODEOF' > /etc/modules-load.d/neco-10g.conf
tcp_bbr
sch_fq
nf_conntrack
fou
ip_gre
MODEOF

    local mod
    for mod in tcp_bbr sch_fq nf_conntrack fou ip_gre; do
        modprobe "$mod" 2>/dev/null || true
    done

    cat << MODPROBEEOF > /etc/modprobe.d/nf_conntrack.conf
options nf_conntrack hashsize=${ct_buckets}
MODPROBEEOF

    if sysctl -w net.netfilter.nf_conntrack_buckets="$ct_buckets" >/dev/null 2>&1; then
        echo -e "${GREEN}  ✓ nf_conntrack_buckets set live to ${ct_buckets}${RESET}"
    else
        echo -e "${YELLOW}  [!] nf_conntrack_buckets is read-only right now; takes effect after reboot.${RESET}"
    fi

    echo "$rtt_prof" > "$RTT_CONF_FILE"
    rm -f /etc/sysctl.d/99-neco-limits.conf /etc/sysctl.d/99-golden-gre.conf 2>/dev/null || true

    cat << SYSEOF > "$SYSCTL_10G_FILE"
# === Neco 10Gbps / 1000+ Online Users Kernel Profile (RTT<=${rtt_prof}ms) ===

net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.ip_forward = 1
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2

# WAN reliability & throughput (keep timestamps & SACK ON; tcp_mem left at default)
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_sack = 1
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_no_metrics_save = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_syncookies = 1

# Socket buffers
net.core.rmem_max = ${sock_max}
net.core.wmem_max = ${sock_max}
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.core.optmem_max = 1048576
net.ipv4.tcp_rmem = 4096 87380 ${tcp_max}
net.ipv4.tcp_wmem = 4096 65536 ${tcp_max}
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384

# Queues, softirq budget & RFS
net.core.somaxconn = 32768
net.ipv4.tcp_max_syn_backlog = 32768
net.core.netdev_max_backlog = 65536
net.core.netdev_budget = 600
net.core.netdev_budget_usecs = 4000
net.core.rps_sock_flow_entries = 65536

# Ports & socket lifecycle
net.ipv4.ip_local_port_range = 10240 65535
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_max_tw_buckets = 1048576
net.ipv4.tcp_max_orphans = 262144

# Connection tracking
net.netfilter.nf_conntrack_max = ${ct_max}
net.netfilter.nf_conntrack_tcp_timeout_established = 1200
net.netfilter.nf_conntrack_tcp_timeout_time_wait = 60
net.netfilter.nf_conntrack_tcp_timeout_fin_wait = 60
net.netfilter.nf_conntrack_tcp_timeout_close_wait = 30
net.netfilter.nf_conntrack_udp_timeout = 30
net.netfilter.nf_conntrack_udp_timeout_stream = 60
net.netfilter.nf_conntrack_tcp_be_liberal = 1

# File descriptor ceilings
fs.file-max = 2097152
fs.nr_open = 2097152
SYSEOF

    sysctl --system >/dev/null 2>&1 || sysctl -p "$SYSCTL_10G_FILE" >/dev/null 2>&1 || true
}

apply_nic_10g_tuning() {
    local iface
    iface=$(get_default_iface)
    [[ -n "$iface" && -d "/sys/class/net/${iface}" ]] || return 0

    ip link set dev "$iface" txqueuelen 10000 2>/dev/null || true

    if command -v ethtool >/dev/null 2>&1; then
        local max_rx max_tx feat
        max_rx=$(ethtool -g "$iface" 2>/dev/null | awk '/Pre-set maximums:/{f=1;next} /Current hardware settings:/{f=0} f && $1=="RX:"{print $2; exit}')
        max_tx=$(ethtool -g "$iface" 2>/dev/null | awk '/Pre-set maximums:/{f=1;next} /Current hardware settings:/{f=0} f && $1=="TX:"{print $2; exit}')
        if [[ "${max_rx:-}" =~ ^[0-9]+$ && "$max_rx" -gt 0 && "${max_tx:-}" =~ ^[0-9]+$ && "$max_tx" -gt 0 ]]; then
            ethtool -G "$iface" rx "$max_rx" tx "$max_tx" 2>/dev/null || true
        fi

        for feat in gro:on gso:on tso:on lro:off rx:on tx:on; do
            ethtool -K "$iface" "${feat%%:*}" "${feat##*:}" 2>/dev/null || true
        done
    fi

    if command -v tc >/dev/null 2>&1; then
        tc qdisc replace dev "$iface" root fq limit 65536 flow_limit 512 buckets 16384 orphan_mask 16383 2>/dev/null || \
            tc qdisc replace dev "$iface" root fq 2>/dev/null || true
    fi

    local cpus mask total_flows=65536 queues flow_cnt rx
    cpus=$(nproc 2>/dev/null || echo 1)
    mask=$(build_rps_mask "$cpus")
    sysctl -w net.core.rps_sock_flow_entries="$total_flows" >/dev/null 2>&1 || true

    queues=$(find "/sys/class/net/${iface}/queues" -maxdepth 1 -name 'rx-*' 2>/dev/null | wc -l)
    if (( queues > 0 )); then
        flow_cnt=$(( total_flows / queues ))
        for rx in /sys/class/net/"$iface"/queues/rx-*; do
            [[ -d "$rx" ]] || continue
            echo "$mask" > "$rx/rps_cpus" 2>/dev/null || true
            echo "$flow_cnt" > "$rx/rps_flow_cnt" 2>/dev/null || true
        done
    fi

    if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files irqbalance.service >/dev/null 2>&1; then
        systemctl enable --now irqbalance >/dev/null 2>&1 || true
    fi
}

apply_tunnel_iface_tuning() {
    local id="$1" proto="$2" extra="$3"
    local dev="neco-${id}"
    ip link show "$dev" >/dev/null 2>&1 || return 0

    if [[ "$proto" == "gre" || "$proto" == "gre-fou" || "$proto" == "icmp" ]]; then
        local def_m="" max_m=1500 m
        case "$proto" in
            gre-fou) def_m=1360 ;;
            icmp)    def_m=1300; max_m=1460 ;;
        esac
        m=$(get_extra_val "$extra" mtu "$def_m")
        if [[ "$m" =~ ^[0-9]+$ ]] && (( m >= 576 && m <= max_m )); then
            ip link set dev "$dev" mtu "$m" 2>/dev/null || true
        fi
    fi

    ip link set dev "$dev" txqueuelen 10000 2>/dev/null || true

    if command -v tc >/dev/null 2>&1; then
        tc qdisc replace dev "$dev" root fq limit 65536 flow_limit 512 buckets 16384 orphan_mask 16383 2>/dev/null || \
            tc qdisc replace dev "$dev" root fq 2>/dev/null || true
    fi

    local cpus mask total_flows=65536 rx
    cpus=$(nproc 2>/dev/null || echo 1)
    mask=$(build_rps_mask "$cpus")
    for rx in /sys/class/net/"$dev"/queues/rx-*; do
        [[ -d "$rx" ]] || continue
        echo "$mask" > "$rx/rps_cpus" 2>/dev/null || true
        echo "$total_flows" > "$rx/rps_flow_cnt" 2>/dev/null || true
    done
}

apply_all_tunnel_tuning_hooks() {
    if [[ -f "$CONFIG_FILE" ]]; then
        local _id _dir _proto _role _peer _tport _ports _ssh _tok _extra
        while IFS='|' read -r _id _dir _proto _role _peer _tport _ports _ssh _tok _extra; do
            [[ -z "$_id" || "$_id" == \#* ]] && continue
            apply_tunnel_iface_tuning "$_id" "$_proto" "$_extra"
        done < "$CONFIG_FILE"
    fi
    apply_nic_10g_tuning
    [[ -f "$SYSCTL_10G_FILE" ]] && sysctl -p "$SYSCTL_10G_FILE" >/dev/null 2>&1 || true
}

apply_service_limits_dropins() {
    local svc_path svc_name
    for svc_path in /etc/systemd/system/x-ui.service /etc/systemd/system/xray.service /etc/systemd/system/neco-*.service /lib/systemd/system/x-ui.service /lib/systemd/system/xray.service; do
        [[ -f "$svc_path" ]] || continue
        svc_name=$(basename "$svc_path")
        [[ "$svc_name" == "neco-nic-tune.service" ]] && continue
        mkdir -p "/etc/systemd/system/${svc_name}.d"
        cat << 'LIMEOF' > "/etc/systemd/system/${svc_name}.d/99-neco-limits.conf"
[Service]
LimitNOFILE=1048576
TasksMax=65536
LIMEOF
    done
    systemctl daemon-reload 2>/dev/null || true
}

has_raw_notrack_for_tunnel() {
    local id="$1" chain
    for chain in PREROUTING OUTPUT; do
        if iptables -t raw -L "$chain" -n 2>/dev/null | grep -Fq "/* neco-notrack-${id} */"; then
            return 0
        fi
    done
    return 1
}

remove_raw_notrack_for_tunnel() {
    local id="$1" chain ln
    for chain in PREROUTING OUTPUT; do
        while read -r ln; do
            [[ "$ln" =~ ^[0-9]+$ ]] && iptables -t raw -D "$chain" "$ln" 2>/dev/null || true
        done < <(iptables -t raw -L "$chain" --line-numbers -n 2>/dev/null \
            | awk -v tag="neco-notrack-${id}" 'index($0, "/* " tag " */"){print $1}' \
            | sort -rn)
    done
}

apply_raw_notrack_for_tunnel() {
    local id="$1" dir="$2" proto="$3" role="$4" peer="$5" tport="$6"
    [[ "$dir" == "direct" ]] || return 0
    [[ "$proto" == "gre" || "$proto" == "gre-fou" ]] || return 0
    local cur_ir="${peer%,*}" cur_fo="${peer#*,}" remote_ip=""
    [[ "$role" == "iran" ]] && remote_ip="$cur_fo" || remote_ip="$cur_ir"
    [[ -n "$remote_ip" && "$remote_ip" != "any" ]] || return 0

    remove_raw_notrack_for_tunnel "$id"
    if [[ "$proto" == "gre" ]]; then
        iptables -t raw -A PREROUTING -s "$remote_ip" -p gre -m comment --comment "neco-notrack-${id}" -j CT --notrack 2>/dev/null || true
        iptables -t raw -A OUTPUT -d "$remote_ip" -p gre -m comment --comment "neco-notrack-${id}" -j CT --notrack 2>/dev/null || true
    elif [[ "$proto" == "gre-fou" && "$tport" =~ ^[0-9]+$ && "$tport" -gt 0 ]]; then
        iptables -t raw -A PREROUTING -s "$remote_ip" -p udp --dport "$tport" -m comment --comment "neco-notrack-${id}" -j CT --notrack 2>/dev/null || true
        iptables -t raw -A PREROUTING -s "$remote_ip" -p udp --sport "$tport" -m comment --comment "neco-notrack-${id}" -j CT --notrack 2>/dev/null || true
        iptables -t raw -A OUTPUT -d "$remote_ip" -p udp --dport "$tport" -m comment --comment "neco-notrack-${id}" -j CT --notrack 2>/dev/null || true
        iptables -t raw -A OUTPUT -d "$remote_ip" -p udp --sport "$tport" -m comment --comment "neco-notrack-${id}" -j CT --notrack 2>/dev/null || true
    fi
}

# ───────── Firewall & Runtime Management ─────────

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
        if [[ ( -z "$ip1" || "$ip1" == "any" ) && ( -z "$ip2" || "$ip2" == "any" ) ]]; then
            conntrack -D -p gre >/dev/null 2>&1 || true
        fi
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
    local octet
    octet=$(get_subnet_octet "$id")
    local FOREIGN_TUN_IP="132.168.${octet}.1"
    local TABLE_ID=$((1000 + id))
    local PORT_FILE="/run/neco-fou-${id}.port"

    ip link del "$TUN_NAME" 2>/dev/null || true
    ip tunnel del "$TUN_NAME" 2>/dev/null || true

    if [[ -f "$PORT_FILE" ]]; then
        local gp
        gp=$(cat "$PORT_FILE" 2>/dev/null)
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
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
EOT
        systemctl daemon-reload >/dev/null 2>&1
        systemctl enable neco-gre.service >/dev/null 2>&1
    fi
}

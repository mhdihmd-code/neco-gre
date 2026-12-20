#!/bin/bash

tune_direct_offloads() {
    local tun="$1" remote_pub="${2:-}"
    command -v ethtool >/dev/null 2>&1 || return 0
    local wan_if="" route_if="" if_list=() iface feat
    wan_if=$(get_default_iface)
    [[ -n "$remote_pub" ]] && route_if=$(ip -4 route get "$remote_pub" 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1)
    [[ -n "$wan_if" ]] && if_list+=("$wan_if")
    [[ -n "$route_if" && "$route_if" != "$wan_if" ]] && if_list+=("$route_if")
    [[ -n "$tun" ]] && if_list+=("$tun")

    # Keep GRO/GSO/TSO & checksums ON for 10G throughput; keep LRO OFF
    for iface in "${if_list[@]}"; do
        for feat in gro:on gso:on tso:on lro:off rx:on tx:on; do
            ethtool -K "$iface" "${feat%%:*}" "${feat##*:}" 2>/dev/null || true
        done
    done
}

add_tcpmss_rules() {
    local tun="$1" tag="$2" mss="${3:-}"
    if [[ -n "$mss" ]]; then
        iptables -t mangle -I FORWARD 1 -o "$tun" -p tcp --tcp-flags SYN,RST SYN -m comment --comment "$tag" -j TCPMSS --set-mss "$mss" 2>/dev/null || true
        iptables -t mangle -I FORWARD 1 -i "$tun" -p tcp --tcp-flags SYN,RST SYN -m comment --comment "$tag" -j TCPMSS --set-mss "$mss" 2>/dev/null || true
        iptables -t mangle -I POSTROUTING 1 -o "$tun" -p tcp --tcp-flags SYN,RST SYN -m comment --comment "$tag" -j TCPMSS --set-mss "$mss" 2>/dev/null || true
    else
        iptables -t mangle -I FORWARD 1 -o "$tun" -p tcp --tcp-flags SYN,RST SYN -m comment --comment "$tag" -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
        iptables -t mangle -I FORWARD 1 -i "$tun" -p tcp --tcp-flags SYN,RST SYN -m comment --comment "$tag" -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
        iptables -t mangle -I POSTROUTING 1 -o "$tun" -p tcp --tcp-flags SYN,RST SYN -m comment --comment "$tag" -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
    fi
}

wizard_add_direct() {
    local TUN_ID="$1"
    echo ""
    echo -e "  ${BOLD}2) Direct Protocol (Layer 3):${RESET}"
    echo -e "   ${YELLOW}${BOLD}1${RESET} ▸ ${BOLD}GRE-FOU${RESET}     ${DIM}• GRE over UDP با encap-csum و MTU 1360${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}Plain GRE${RESET}   ${DIM}• تانل GRE استاندارد روی پروتکل 47${RESET}"
    echo -e "   ${GREEN}${BOLD}3${RESET} ▸ ${BOLD}Direct ICMP${RESET} ${DIM}• تانل لایه ۳ داخل پکت Ping (عبور از فایروال‌های سخت‌گیر)${RESET}"
    read -p "  Select [1-3, default: 1]: " DP_OPT
    local PROTO="gre-fou"
    case "$DP_OPT" in
        2) PROTO="gre" ;;
        3) PROTO="icmp" ;;
        *) PROTO="gre-fou" ;;
    esac

    echo ""
    echo -e "  ${BOLD}3) Server Role:${RESET}"
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}IRAN${RESET}"
    echo -e "   ${YELLOW}${BOLD}2${RESET} ▸ ${BOLD}FOREIGN${RESET}"
    read -p "  Select [1-2]: " D_LOC
    local ROLE=""
    [[ "$D_LOC" == "1" ]] && ROLE="iran"
    [[ "$D_LOC" == "2" ]] && ROLE="foreign"
    [[ -z "$ROLE" ]] && { echo -e "${RED}  ✗ Invalid selection.${RESET}"; return 1; }

    echo ""
    echo -e "  ${BOLD}4) Public IPs:${RESET}"
    read -p "  IRAN Public IP   : " IP_IR
    read -p "  FOREIGN Public IP: " IP_FO
    IP_IR="${IP_IR//|/}"; IP_IR="${IP_IR// /}"
    IP_FO="${IP_FO//|/}"; IP_FO="${IP_FO// /}"
    [[ -z "$IP_IR" || -z "$IP_FO" ]] && { echo -e "${RED}  ✗ IPs cannot be empty.${RESET}"; return 1; }

    local TPORT="0" EXTRA=""
    if [[ "$PROTO" == "gre-fou" ]]; then
        local def_udp=$((18500 + TUN_ID))
        read -p "  FOU UDP Port [default: ${def_udp}]: " IN_UDP
        TPORT="${IN_UDP:-$def_udp}"; TPORT="${TPORT//|/}"; TPORT="${TPORT// /}"
        if ! [[ "$TPORT" =~ ^[0-9]+$ ]] || (( TPORT < 1 || TPORT > 65535 )); then
            echo -e "${RED}  ✗ Invalid UDP port (1-65535).${RESET}"; return 1
        fi
        read -p "  Interface MTU [576-1500, default: 1360]: " IN_MTU
        IN_MTU="${IN_MTU:-1360}"; IN_MTU="${IN_MTU// /}"
        if ! [[ "$IN_MTU" =~ ^[0-9]+$ ]] || (( IN_MTU < 576 || IN_MTU > 1500 )); then IN_MTU=1360; fi
        EXTRA="mtu=${IN_MTU}"
    elif [[ "$PROTO" == "icmp" ]]; then
        local def_key
        def_key=$(gen_token "$TUN_ID")
        read -p "  ICMP Obfuscation Key (same on both servers) [default: ${def_key}]: " IN_KEY
        IN_KEY="${IN_KEY:-$def_key}"; IN_KEY="${IN_KEY//|/}"; IN_KEY="${IN_KEY// /}"
        read -p "  Interface MTU [576-1460, default: 1300]: " IN_MTU
        IN_MTU="${IN_MTU:-1300}"; IN_MTU="${IN_MTU// /}"
        if ! [[ "$IN_MTU" =~ ^[0-9]+$ ]] || (( IN_MTU < 576 || IN_MTU > 1460 )); then IN_MTU=1300; fi
        EXTRA="key=${IN_KEY};mtu=${IN_MTU}"
    else
        read -p "  Interface MTU [576-1500, blank for default]: " IN_MTU
        IN_MTU="${IN_MTU// /}"
        if [[ "$IN_MTU" =~ ^[0-9]+$ ]] && (( IN_MTU >= 576 && IN_MTU <= 1500 )); then
            EXTRA="mtu=${IN_MTU}"
        fi
    fi

    echo ""
    echo -e "  ${BOLD}5) Forward Mode:${RESET}"
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Masquerade${RESET} ${DIM}• پیش‌فرض${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}Real IP${RESET}    ${DIM}• نمایش آی‌پی واقعی کاربر${RESET}"
    read -p "  Select [1-2, default: 1]: " M_OPT
    local FWD_MODE="masquerade"
    [[ "$M_OPT" == "2" ]] && FWD_MODE="realip"

    local PORTS="-" SSH_PORT="22"
    if [[ "$ROLE" == "iran" ]]; then
        echo ""
        read -p "  Ports to Forward (e.g. 443,8443 or all) [default: all]: " IN_P
        PORTS="${IN_P:-all}"; PORTS="${PORTS//|/}"; PORTS="${PORTS// /}"
        if [[ "$PORTS" == "all" ]]; then
            local det_ssh
            det_ssh=$(get_protected_ssh_ports "22" | tail -n1)
            read -p "  SSH Port to protect [default: ${det_ssh}]: " IN_SSH
            SSH_PORT="${IN_SSH:-$det_ssh}"; SSH_PORT="${SSH_PORT// /}"
        fi
    fi

    echo "${TUN_ID}|direct|${PROTO}|${ROLE}|${IP_IR},${IP_FO}|${TPORT}|${PORTS}|${SSH_PORT}|${FWD_MODE}|${EXTRA}" >> "$CONFIG_FILE"
    rebuild_nat
    start_direct_tunnel "$TUN_ID" "$PROTO" "$ROLE" "${IP_IR},${IP_FO}" "$TPORT" "$FWD_MODE" "$EXTRA"
    rebuild_nat
    setup_persistence
    echo -e "${GREEN}${BOLD}  ✓ Direct ${PROTO^^} tunnel neco-${TUN_ID} is ACTIVE!${RESET}"
    if [[ "$PROTO" == "icmp" ]]; then
        echo -e "  ${YELLOW}  نکته: روی سرور مقابل هم دقیقاً همین ICMP Key ($(get_extra_val "$EXTRA" key "")) را وارد کنید${RESET}"
    fi
}

start_direct_tunnel() {
    local id="$1" proto="$2" role="$3" peer="$4" tport="$5" fwd_mode="${6:-masquerade}" extra="$7"
    local IP_IRAN="${peer%,*}" IP_FOREIGN="${peer#*,}"
    local TUN_NAME="neco-${id}"
    local octet
    octet=$(get_subnet_octet "$id")
    local IRAN_TUN_IP="132.168.${octet}.2" FOREIGN_TUN_IP="132.168.${octet}.1"
    local LOCAL_PUB="$IP_IRAN" REMOTE_PUB="$IP_FOREIGN" LOCAL_TUN_IP="$IRAN_TUN_IP"
    [[ "$role" == "foreign" ]] && { LOCAL_PUB="$IP_FOREIGN"; REMOTE_PUB="$IP_IRAN"; LOCAL_TUN_IP="$FOREIGN_TUN_IP"; }
    local TABLE_ID=$((1000 + id)) GRE_KEY=$((1000 + id))
    local TAG="neco-tun-${id}"

    stop_tunnel_runtime "$id"
    flush_peer_conntrack "$IP_IRAN" "$IP_FOREIGN"

    if [[ "$proto" == "icmp" ]]; then
        local ikey mtu SVC_NAME SVC_FILE MARK_HEX tries=0
        ikey=$(get_extra_val "$extra" key "neco${id}")
        mtu=$(get_extra_val "$extra" mtu 1300)
        SVC_NAME="neco-icmp-${id}.service"
        SVC_FILE="/etc/systemd/system/${SVC_NAME}"
        MARK_HEX=$(printf '0x%x' $((0x1c00 + id)))

        echo -e "${CYAN}  [*] Starting Direct ICMP #${id} (${TUN_NAME} <-> ${REMOTE_PUB} • MTU ${mtu})...${RESET}"

        cat <<EOT > "$SVC_FILE"
[Unit]
Description=Neco Direct ICMP Layer-3 Tunnel #${id}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${ICMP_BIN} ${role} ${TUN_NAME} ${REMOTE_PUB} ${ikey} ${id}
Restart=always
RestartSec=2
Nice=-5
LimitNOFILE=1048576
TasksMax=65536

[Install]
WantedBy=multi-user.target
EOT
        systemctl daemon-reload >/dev/null 2>&1
        systemctl enable "$SVC_NAME" >/dev/null 2>&1
        systemctl restart "$SVC_NAME" >/dev/null 2>&1

        while ! ip link show "$TUN_NAME" >/dev/null 2>&1 && (( tries < 15 )); do
            sleep 0.2; tries=$((tries + 1))
        done
        if ! ip link show "$TUN_NAME" >/dev/null 2>&1; then
            echo -e "${RED}  ✗ ${SVC_NAME} failed to create ${TUN_NAME}.${RESET}"
            journalctl -u "$SVC_NAME" -n 5 --no-pager 2>/dev/null || true
            return 1
        fi

        ip link set "$TUN_NAME" mtu "$mtu" txqueuelen 10000 up
        ip addr replace "${LOCAL_TUN_IP}/30" dev "$TUN_NAME"
        apply_tunnel_iface_tuning "$id" "$proto" "$extra"
        sysctl -w net.ipv4.conf.all.rp_filter=2 >/dev/null
        sysctl -w net.ipv4.conf.default.rp_filter=2 >/dev/null
        sysctl -w "net.ipv4.conf.${TUN_NAME}.rp_filter=2" >/dev/null
        [[ "$role" == "iran" ]] && sysctl -w net.ipv4.ip_forward=1 >/dev/null

        iptables -I INPUT 1 -s "$REMOTE_PUB" -p icmp -m comment --comment "$TAG" -j ACCEPT
        iptables -I OUTPUT 1 -d "$REMOTE_PUB" -p icmp -m mark --mark "$MARK_HEX" -m comment --comment "$TAG" -j ACCEPT
        if [[ "$role" == "foreign" ]]; then
            # Block duplicate kernel Echo Replies to IRAN while allowing our marked ICMP engine
            iptables -I OUTPUT 2 -d "$REMOTE_PUB" -p icmp --icmp-type echo-reply -m mark ! --mark "$MARK_HEX" -m comment --comment "$TAG" -j DROP
        fi
        iptables -I FORWARD 1 -i "$TUN_NAME" -m comment --comment "$TAG" -j ACCEPT
        iptables -I FORWARD 1 -o "$TUN_NAME" -m comment --comment "$TAG" -j ACCEPT
        add_tcpmss_rules "$TUN_NAME" "$TAG" "$((mtu - 40))"

    elif [[ "$proto" == "gre" ]]; then
        modprobe ip_gre 2>/dev/null || true
        echo -e "${CYAN}  [*] Starting ${role^^} Plain GRE (${TUN_NAME})...${RESET}"
        if ! ip tunnel add "$TUN_NAME" mode gre local "$LOCAL_PUB" remote "$REMOTE_PUB" key "$GRE_KEY" ttl 255; then
            echo -e "${RED}  ✗ Failed to create Plain GRE tunnel ${TUN_NAME}.${RESET}"
            return 1
        fi
        ip link set "$TUN_NAME" txqueuelen 10000 up
        ip addr replace "${LOCAL_TUN_IP}/30" dev "$TUN_NAME"
        apply_tunnel_iface_tuning "$id" "$proto" "$extra"
        tune_direct_offloads "$TUN_NAME" "$REMOTE_PUB"
        [[ "$role" == "iran" ]] && sysctl -w net.ipv4.ip_forward=1 >/dev/null
        sysctl -w net.ipv4.conf.all.rp_filter=2 >/dev/null
        sysctl -w net.ipv4.conf.default.rp_filter=2 >/dev/null
        sysctl -w "net.ipv4.conf.${TUN_NAME}.rp_filter=2" >/dev/null

        iptables -I INPUT 1 -s "$REMOTE_PUB" -p gre -m comment --comment "$TAG" -j ACCEPT 2>/dev/null || true
        iptables -I FORWARD 1 -i "$TUN_NAME" -m comment --comment "$TAG" -j ACCEPT
        iptables -I FORWARD 1 -o "$TUN_NAME" -m comment --comment "$TAG" -j ACCEPT
        add_tcpmss_rules "$TUN_NAME" "$TAG"

    else
        modprobe fou 2>/dev/null || true
        modprobe ip_gre 2>/dev/null || true
        local mtu BIND_IP
        mtu=$(get_extra_val "$extra" mtu 1360)
        BIND_IP=$(get_bind_ip_for "$REMOTE_PUB" "$LOCAL_PUB")

        echo -e "${CYAN}  [*] Starting ${TUN_NAME} (GRE-FOU UDP :${tport} • MTU ${mtu})...${RESET}"
        if ! ip fou show 2>/dev/null | grep -Eq "(^|[[:space:]])port ${tport}([[:space:]]|$)"; then
            ip fou add port "$tport" ipproto 47 2>/dev/null || true
        fi
        echo "$tport" > "/run/neco-fou-${id}.port"

        if ! {
            ip link add name "$TUN_NAME" type gre local "$BIND_IP" remote "$REMOTE_PUB" key "$GRE_KEY" ttl 255 nopmtudisc encap fou encap-sport "$tport" encap-dport "$tport" encap-csum 2>/dev/null || \
            ip link add name "$TUN_NAME" type gre local "$BIND_IP" remote "$REMOTE_PUB" key "$GRE_KEY" ttl 255 nopmtudisc encap fou encap-sport "$tport" encap-dport "$tport"
        }; then
            echo -e "${RED}  ✗ Failed to create GRE-FOU tunnel ${TUN_NAME}.${RESET}"
            return 1
        fi

        sysctl -w "net.ipv6.conf.${TUN_NAME}.disable_ipv6=1" >/dev/null 2>&1 || true
        ip link set "$TUN_NAME" mtu "$mtu" txqueuelen 10000 up
        ip addr replace "${LOCAL_TUN_IP}/30" dev "$TUN_NAME"

        apply_tunnel_iface_tuning "$id" "$proto" "$extra"
        tune_direct_offloads "$TUN_NAME" "$REMOTE_PUB"
        sysctl -w net.ipv4.conf.all.rp_filter=2 >/dev/null
        sysctl -w net.ipv4.conf.default.rp_filter=2 >/dev/null
        sysctl -w "net.ipv4.conf.${TUN_NAME}.rp_filter=2" >/dev/null

        iptables -I INPUT 1 -s "$REMOTE_PUB" -p udp --dport "$tport" -m comment --comment "$TAG" -j ACCEPT
        iptables -I OUTPUT 1 -d "$REMOTE_PUB" -p udp --dport "$tport" -m comment --comment "$TAG" -j ACCEPT
        iptables -I FORWARD 1 -i "$TUN_NAME" -m comment --comment "$TAG" -j ACCEPT
        iptables -I FORWARD 1 -o "$TUN_NAME" -m comment --comment "$TAG" -j ACCEPT
        add_tcpmss_rules "$TUN_NAME" "$TAG" "$((mtu - 60))"
        [[ "$role" == "iran" ]] && sysctl -w net.ipv4.ip_forward=1 >/dev/null
    fi

    if [[ "$role" == "foreign" && "$fwd_mode" == "realip" ]]; then
        ip route replace default via "$IRAN_TUN_IP" dev "$TUN_NAME" table "$TABLE_ID"
        ip rule del from "$FOREIGN_TUN_IP" table "$TABLE_ID" 2>/dev/null || true
        ip rule add from "$FOREIGN_TUN_IP" table "$TABLE_ID"
    fi
}

test_direct_tunnel() {
    local id="$1" proto="$2" role="$3"
    local octet
    octet=$(get_subnet_octet "$id")
    local PEER_TUN="132.168.${octet}.1"
    [[ "$role" == "foreign" ]] && PEER_TUN="132.168.${octet}.2"

    if ip link show "neco-${id}" >/dev/null 2>&1; then
        local cur_mtu cur_qlen nt_state="OFF"
        cur_mtu=$(ip -o link show "neco-${id}" 2>/dev/null | sed -n 's/.*mtu \([0-9]*\).*/\1/p')
        cur_qlen=$(ip -o link show "neco-${id}" 2>/dev/null | sed -n 's/.*qlen \([0-9]*\).*/\1/p')
        has_raw_notrack_for_tunnel "$id" && nt_state="ON"
        echo -e "  ${BOLD}Interface neco-${id} :${RESET} ${GREEN}● UP${RESET} ${DIM}• ${proto^^} • MTU ${cur_mtu:-?} • qlen ${cur_qlen:-?} • RAW notrack: ${nt_state}${RESET}"
    else
        echo -e "  ${BOLD}Interface neco-${id} :${RESET} ${RED}○ DOWN${RESET}"
    fi

    echo -e "  ${DIM}Pinging peer ${PEER_TUN}...${RESET}"
    if ping -c 3 -W 2 "$PEER_TUN"; then
        echo -e "\n  ${GREEN}${BOLD}✓ Direct Tunnel neco-${id} is CONNECTED!${RESET}"
    else
        echo -e "\n  ${RED}${BOLD}✗ No ping reply from ${PEER_TUN}.${RESET}"
    fi
}

#!/bin/bash

wizard_add_reverse() {
    local TUN_ID="$1"
    echo ""
    echo -e "  ${BOLD}2) Reverse Protocol:${RESET}"
    echo -e "     ${DIM}انتخاب پروتکل ریورس (خارج به ایران وصل می‌شود)${RESET}"
    echo -e "   ${GREEN}${BOLD}1${RESET} ▸ ${BOLD}TCP-MUX${RESET}     ${DIM}• مالتی‌پلکس سریع با BBR + ضد Bufferbloat${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}WS-MUX${RESET}      ${DIM}• مالتی‌پلکس روی WebSocket با Host و Path دلخواه${RESET}"
    echo -e "   ${YELLOW}${BOLD}3${RESET} ▸ ${BOLD}KCP-MUX${RESET}     ${DIM}• ریورس UDP over KCP (مقاوم در برابر پکت‌لاست)${RESET}"
    echo -e "   ${BLUE}${BOLD}4${RESET} ▸ ${BOLD}TCP-POOL${RESET}    ${DIM}• استخر TCP آماده بدون Mux (حذف HoL • پینگ خطی)${RESET}"
    echo -e "   ${MAGENTA}${BOLD}5${RESET} ▸ ${BOLD}TCP-STEALTH${RESET} ${DIM}• بدون ردپا • رمزنگاری پویا + پدینگ + فریب Nginx 404${RESET}"
    read -p "  Select [1-5, default: 5]: " RP_OPT
    local PROTO="stealth"
    case "$RP_OPT" in
        1) PROTO="tcpmux" ;;
        2) PROTO="wsmux" ;;
        3) PROTO="kcpmux" ;;
        4) PROTO="tcppool" ;;
        *) PROTO="stealth" ;;
    esac

    echo ""
    echo -e "  ${BOLD}3) Server Role:${RESET}"
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}IRAN (Listener)${RESET}     ${DIM}• پورت تانل و پورت کانفیگ کاربران را می‌گیرد${RESET}"
    echo -e "   ${YELLOW}${BOLD}2${RESET} ▸ ${BOLD}FOREIGN (Connector)${RESET} ${DIM}• آدرس سرور ایران را می‌گیرد و به آن وصل می‌شود${RESET}"
    read -p "  Select [1-2]: " R_LOC
    local ROLE=""
    [[ "$R_LOC" == "1" ]] && ROLE="iran"
    [[ "$R_LOC" == "2" ]] && ROLE="foreign"
    [[ -z "$ROLE" ]] && { echo -e "${RED}  ✗ Invalid selection.${RESET}"; return 1; }

    local DEF_PORT=$((18600 + TUN_ID))
    [[ "$PROTO" == "wsmux" ]] && DEF_PORT=$((18700 + TUN_ID))
    [[ "$PROTO" == "kcpmux" ]] && DEF_PORT=$((18800 + TUN_ID))
    [[ "$PROTO" == "tcppool" ]] && DEF_PORT=$((18900 + TUN_ID))
    [[ "$PROTO" == "stealth" ]] && DEF_PORT=8443

    local PEER="" TPORT="" PORTS="-" SSH_PORT="22" TOKEN="" EXTRA=""

    if [[ "$ROLE" == "iran" ]]; then
        echo ""
        echo -e "  ${BOLD}4) IRAN Listener Settings (${PROTO^^}):${RESET}"
        read -p "  Tunnel Bind Port [default: ${DEF_PORT}]: " IN_TP
        TPORT=${IN_TP:-$DEF_PORT}; TPORT=${TPORT// /}
        if ! [[ "$TPORT" =~ ^[0-9]+$ ]] || (( TPORT < 1 || TPORT > 65535 )); then
            echo -e "${RED}  ✗ Invalid port.${RESET}"; return 1
        fi

        echo -e "  ${DIM}پورت‌های کانفیگ کاربران که باید فوروارد شوند (مثال: 443,2053 یا 10000:20000 یا all)${RESET}"
        read -p "  Config/User Ports [default: 443]: " IN_P
        PORTS=${IN_P:-443}; PORTS=${PORTS// /}
        if [[ "$PORTS" == "all" ]]; then
            local det_ssh=$(get_protected_ssh_ports "22" | tail -n1)
            read -p "  SSH Port to protect [default: ${det_ssh}]: " IN_SSH
            SSH_PORT=${IN_SSH:-$det_ssh}
        fi

        read -p "  Allowed Foreign IP [default: any]: " IN_ALLOW
        PEER=${IN_ALLOW:-any}; PEER=${PEER// /}

        local auto_tok=$(gen_token "$TUN_ID")
        read -p "  Auth Token [default: ${auto_tok}]: " IN_TOK
        TOKEN=${IN_TOK:-$auto_tok}; TOKEN=${TOKEN// /}

        if [[ "$PROTO" == "wsmux" ]]; then
            read -p "  WebSocket Path [default: /ws]: " IN_PATH
            EXTRA="path=${IN_PATH:-/ws}"
        elif [[ "$PROTO" == "kcpmux" ]]; then
            read -p "  KCP Mode (fast/normal) [default: fast]: " IN_MODE
            read -p "  KCP MTU [default: 1350]: " IN_MTU
            EXTRA="mode=${IN_MODE:-fast};mtu=${IN_MTU:-1350}"
        elif [[ "$PROTO" == "stealth" ]]; then
            EXTRA="decoy=nginx404"
        else
            EXTRA="nodelay=1"
        fi
    else
        echo ""
        echo -e "  ${BOLD}4) FOREIGN Connector Settings (${PROTO^^}):${RESET}"
        read -p "  IRAN Server Address (IP or Domain): " IN_IR
        PEER=${IN_IR// /}
        [[ -z "$PEER" ]] && { echo -e "${RED}  ✗ IRAN address cannot be empty.${RESET}"; return 1; }

        read -p "  IRAN Tunnel Port [default: ${DEF_PORT}]: " IN_TP
        TPORT=${IN_TP:-$DEF_PORT}; TPORT=${TPORT// /}
        if ! [[ "$TPORT" =~ ^[0-9]+$ ]] || (( TPORT < 1 || TPORT > 65535 )); then
            echo -e "${RED}  ✗ Invalid port.${RESET}"; return 1
        fi

        read -p "  Auth Token (exact same as IRAN): " IN_TOK
        TOKEN=${IN_TOK// /}
        [[ -z "$TOKEN" ]] && { echo -e "${RED}  ✗ Token cannot be empty.${RESET}"; return 1; }

        local def_ch=8 max_ch=32 lbl="Mux Channels"
        [[ "$PROTO" == "kcpmux" ]] && def_ch=4
        if [[ "$PROTO" == "tcppool" || "$PROTO" == "stealth" ]]; then
            def_ch=16; max_ch=64; lbl="Idle Pool Size"
        fi
        read -p "  ${lbl} [2-${max_ch}, default: ${def_ch}]: " IN_CH
        IN_CH=${IN_CH:-$def_ch}; IN_CH=${IN_CH// /}
        if ! [[ "$IN_CH" =~ ^[0-9]+$ ]] || (( IN_CH < 1 || IN_CH > max_ch )); then
            IN_CH=$def_ch
        fi

        if [[ "$PROTO" == "wsmux" ]]; then
            read -p "  WebSocket Host Header [default: ${PEER}]: " IN_HOST
            read -p "  WebSocket Path [default: /ws]: " IN_PATH
            EXTRA="ch=${IN_CH};host=${IN_HOST:-$PEER};path=${IN_PATH:-/ws}"
        elif [[ "$PROTO" == "kcpmux" ]]; then
            read -p "  KCP Mode (fast/normal) [default: fast]: " IN_MODE
            read -p "  KCP MTU [default: 1350]: " IN_MTU
            EXTRA="ch=${IN_CH};mode=${IN_MODE:-fast};mtu=${IN_MTU:-1350}"
        else
            EXTRA="ch=${IN_CH}"
        fi
    fi

    echo "${TUN_ID}|reverse|${PROTO}|${ROLE}|${PEER}|${TPORT}|${PORTS}|${SSH_PORT}|${TOKEN}|${EXTRA}" >> "$CONFIG_FILE"
    rebuild_nat
    start_reverse_tunnel "$TUN_ID" "$PROTO" "$ROLE" "$PEER" "$TPORT" "$TOKEN" "$EXTRA"
    rebuild_nat
    setup_persistence

    echo -e "${GREEN}${BOLD}  ✓ Reverse ${PROTO^^} tunnel #${TUN_ID} is ACTIVE!${RESET}"
    if [[ "$ROLE" == "iran" ]]; then
        echo -e "  ${YELLOW}  ┌─ مشخصات جهت وارد کردن روی سرور خارج:${RESET}"
        echo -e "  ${YELLOW}  │  Tunnel ID : ${TUN_ID}  |  Protocol: ${PROTO^^}${RESET}"
        echo -e "  ${YELLOW}  │  Port      : ${TPORT}  |  Token: ${TOKEN}${RESET}"
        [[ "$PROTO" == "wsmux" ]] && echo -e "  ${YELLOW}  │  WS Path   : $(get_extra_val "$EXTRA" path /ws)${RESET}"
        [[ "$PROTO" == "kcpmux" ]] && echo -e "  ${YELLOW}  │  KCP Mode  : $(get_extra_val "$EXTRA" mode fast) | MTU: $(get_extra_val "$EXTRA" mtu 1350)${RESET}"
        [[ "$PROTO" == "stealth" ]] && echo -e "  ${YELLOW}  │  Anti-Probe: Nginx 404 Decoy + Dynamic Keystream${RESET}"
        echo -e "  ${YELLOW}  └─────────────────────────────────────────${RESET}"
    fi
}

start_reverse_tunnel() {
    local id="$1" proto="$2" role="$3" peer="$4" tport="$5" token="$6" extra="$7"
    local ENTRY_PORT=$((17600 + id))
    local STATS_FILE="/run/neco-rev-${id}.stats"
    local SVC_NAME="neco-rev-${id}.service"
    local SVC_FILE="/etc/systemd/system/${SVC_NAME}"
    local TAG="neco-tun-${id}"
    local EXEC_CMD=""

    stop_tunnel_runtime "$id"
    apply_kernel_limits

    if [[ "$proto" == "kcpmux" ]]; then
        local mode=$(get_extra_val "$extra" mode fast)
        local mtu=$(get_extra_val "$extra" mtu 1350)
        local ch=$(get_extra_val "$extra" ch 4)
        if [[ "$role" == "iran" ]]; then
            echo -e "${CYAN}  [*] Starting Reverse KCP-MUX #${id} (IRAN UDP :${tport})...${RESET}"
            EXEC_CMD="${KCP_BIN} iran ${ENTRY_PORT} ${tport} ${peer} ${token} ${STATS_FILE} ${mode} ${mtu}"
            iptables -I INPUT 1 -p tcp --dport "$ENTRY_PORT" -m comment --comment "$TAG" -j ACCEPT
            if [[ "$peer" != "any" && "$peer" != "0.0.0.0" ]]; then
                iptables -I INPUT 1 -s "$peer" -p udp --dport "$tport" -m comment --comment "$TAG" -j ACCEPT
                iptables -I OUTPUT 1 -d "$peer" -p udp --sport "$tport" -m comment --comment "$TAG" -j ACCEPT
            else
                iptables -I INPUT 1 -p udp --dport "$tport" -m comment --comment "$TAG" -j ACCEPT
            fi
            sysctl -w net.ipv4.ip_forward=1 >/dev/null
        else
            echo -e "${CYAN}  [*] Starting Reverse KCP-MUX #${id} (FOREIGN ${ch}ch -> ${peer}:${tport})...${RESET}"
            EXEC_CMD="${KCP_BIN} foreign ${peer} ${tport} ${token} ${STATS_FILE} ${ch} ${mode} ${mtu}"
            iptables -I OUTPUT 1 -p udp --dport "$tport" -m comment --comment "$TAG" -j ACCEPT
            iptables -I INPUT 1 -p udp --sport "$tport" -m comment --comment "$TAG" -j ACCEPT
        fi
    elif [[ "$proto" == "tcppool" || "$proto" == "stealth" ]]; then
        local smode="pool"; [[ "$proto" == "stealth" ]] && smode="stealth"
        local psize=$(get_extra_val "$extra" ch 16)
        if [[ "$role" == "iran" ]]; then
            echo -e "${CYAN}  [*] Starting Reverse ${proto^^} #${id} (IRAN TCP :${tport})...${RESET}"
            EXEC_CMD="${STEALTH_BIN} iran ${smode} ${ENTRY_PORT} ${tport} ${peer} ${token} ${STATS_FILE}"
            iptables -I INPUT 1 -p tcp --dport "$ENTRY_PORT" -m comment --comment "$TAG" -j ACCEPT
            if [[ "$peer" != "any" && "$peer" != "0.0.0.0" ]]; then
                iptables -I INPUT 1 -s "$peer" -p tcp --dport "$tport" -m comment --comment "$TAG" -j ACCEPT
                iptables -I OUTPUT 1 -d "$peer" -p tcp --sport "$tport" -m comment --comment "$TAG" -j ACCEPT
            else
                iptables -I INPUT 1 -p tcp --dport "$tport" -m comment --comment "$TAG" -j ACCEPT
            fi
            sysctl -w net.ipv4.ip_forward=1 >/dev/null
        else
            echo -e "${CYAN}  [*] Starting Reverse ${proto^^} #${id} (FOREIGN pool=${psize} -> ${peer}:${tport})...${RESET}"
            EXEC_CMD="${STEALTH_BIN} foreign ${smode} ${peer} ${tport} ${token} ${STATS_FILE} ${psize}"
            iptables -I OUTPUT 1 -p tcp --dport "$tport" -m comment --comment "$TAG" -j ACCEPT
            iptables -I INPUT 1 -p tcp --sport "$tport" -m comment --comment "$TAG" -j ACCEPT
        fi
    else
        local mode_arg="tcp"; [[ "$proto" == "wsmux" ]] && mode_arg="ws"
        local ch=$(get_extra_val "$extra" ch 8)
        local ws_host=$(get_extra_val "$extra" host "$peer")
        local ws_path=$(get_extra_val "$extra" path "/ws")
        if [[ "$role" == "iran" ]]; then
            echo -e "${CYAN}  [*] Starting Reverse ${proto^^} #${id} (IRAN TCP :${tport})...${RESET}"
            EXEC_CMD="${TCP_BIN} iran ${mode_arg} ${ENTRY_PORT} ${tport} ${peer} ${token} ${STATS_FILE} ${ws_path}"
            iptables -I INPUT 1 -p tcp --dport "$ENTRY_PORT" -m comment --comment "$TAG" -j ACCEPT
            if [[ "$peer" != "any" && "$peer" != "0.0.0.0" ]]; then
                iptables -I INPUT 1 -s "$peer" -p tcp --dport "$tport" -m comment --comment "$TAG" -j ACCEPT
                iptables -I OUTPUT 1 -d "$peer" -p tcp --sport "$tport" -m comment --comment "$TAG" -j ACCEPT
            else
                iptables -I INPUT 1 -p tcp --dport "$tport" -m comment --comment "$TAG" -j ACCEPT
            fi
            sysctl -w net.ipv4.ip_forward=1 >/dev/null
        else
            echo -e "${CYAN}  [*] Starting Reverse ${proto^^} #${id} (FOREIGN ${ch}ch -> ${peer}:${tport})...${RESET}"
            EXEC_CMD="${TCP_BIN} foreign ${mode_arg} ${peer} ${tport} ${token} ${STATS_FILE} ${ch} ${ws_host} ${ws_path}"
            iptables -I OUTPUT 1 -p tcp --dport "$tport" -m comment --comment "$TAG" -j ACCEPT
            iptables -I INPUT 1 -p tcp --sport "$tport" -m comment --comment "$TAG" -j ACCEPT
        fi
    fi

    cat <<EOT > "$SVC_FILE"
[Unit]
Description=Neco Reverse ${proto^^} Tunnel #${id}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${EXEC_CMD}
Restart=always
RestartSec=2
LimitNOFILE=262144
Nice=-5

[Install]
WantedBy=multi-user.target
EOT

    systemctl daemon-reload >/dev/null 2>&1
    systemctl enable "$SVC_NAME" >/dev/null 2>&1
    systemctl restart "$SVC_NAME" >/dev/null 2>&1
    sleep 0.5
    if ! systemctl is-active --quiet "$SVC_NAME"; then
        echo -e "${RED}  ✗ ${SVC_NAME} failed to start:${RESET}"
        journalctl -u "$SVC_NAME" -n 6 --no-pager 2>/dev/null || true
        return 1
    fi
    return 0
}

test_reverse_tunnel() {
    local id="$1" proto="$2" role="$3" peer="$4" tport="$5" token="$6" extra="$7"
    local st_f="/run/neco-rev-${id}.stats"
    local ach="0"

    if systemctl is-active --quiet "neco-rev-${id}.service"; then
        echo -e "  ${BOLD}Service neco-rev-${id} :${RESET} ${GREEN}● RUNNING${RESET} ${DIM}• ${proto^^} :${tport}${RESET}"
    else
        echo -e "  ${BOLD}Service neco-rev-${id} :${RESET} ${RED}○ STOPPED${RESET}"
    fi

    if [[ -f "$st_f" ]]; then
        local wrk ac tc ba bb rtt tch dh
        wrk=$(awk -F= '$1=="workers"{print $2}' "$st_f")
        ach=$(awk -F= '$1=="active_channels"{print $2}' "$st_f")
        tch=$(awk -F= '$1=="target_channels"{print $2}' "$st_f")
        ac=$(awk -F= '$1=="active_conns"{print $2}' "$st_f")
        tc=$(awk -F= '$1=="total_conns"{print $2}' "$st_f")
        ba=$(awk -F= '$1=="bytes_a2b"{print $2}' "$st_f")
        bb=$(awk -F= '$1=="bytes_b2a"{print $2}' "$st_f")
        rtt=$(awk -F= '$1=="last_rtt_ms"{print $2}' "$st_f")
        dh=$(awk -F= '$1=="decoy_hits"{print $2}' "$st_f")
        if [[ "$role" == "foreign" ]]; then
            echo -e "  ${BOLD}Ready Channels/Pool :${RESET} ${GREEN}${ach:-0}/${tch:-?} -> ${peer}:${tport}${RESET} ${DIM}(workers: ${wrk:-1})${RESET}"
            [[ -n "$rtt" && "$rtt" != "0.00" ]] && echo -e "  ${BOLD}Live Channel RTT    :${RESET} ${CYAN}${rtt} ms${RESET}"
        else
            echo -e "  ${BOLD}Ready Channels/Pool :${RESET} ${GREEN}${ach:-0} connected${RESET} ${DIM}(allow: ${peer})${RESET}"
            [[ "$proto" == "stealth" && -n "$dh" ]] && echo -e "  ${BOLD}Probes Deflected    :${RESET} ${MAGENTA}${dh} (Nginx 404 Decoy)${RESET}"
        fi
        echo -e "  ${BOLD}Active User Conns   :${RESET} ${YELLOW}${ac:-0}${RESET} ${DIM}• Total: ${tc:-0}${RESET}"
        echo -e "  ${BOLD}Relayed Traffic     :${RESET} Up $(human_bytes "${ba:-0}") / Down $(human_bytes "${bb:-0}")"
    fi

    if [[ "$role" == "foreign" ]]; then
        echo -e "  ${DIM}Testing ${proto^^} handshake to IRAN ${peer}:${tport}...${RESET}"
        local res="FAIL"
        if [[ "$proto" == "kcpmux" ]]; then
            res=$("$KCP_BIN" ping "$peer" "$tport" "$token" 2>/dev/null || echo "FAIL")
        elif [[ "$proto" == "tcppool" || "$proto" == "stealth" ]]; then
            local sm="pool"; [[ "$proto" == "stealth" ]] && sm="stealth"
            res=$("$STEALTH_BIN" ping "$sm" "$peer" "$tport" "$token" 2>/dev/null || echo "FAIL")
        else
            local mode_arg="tcp"; [[ "$proto" == "wsmux" ]] && mode_arg="ws"
            local ws_host=$(get_extra_val "$extra" host "$peer")
            local ws_path=$(get_extra_val "$extra" path "/ws")
            res=$("$TCP_BIN" ping "$mode_arg" "$peer" "$tport" "$token" "$ws_host" "$ws_path" 2>/dev/null || echo "FAIL")
        fi
        echo ""
        if [[ "$res" == OK* ]]; then
            echo -e "  ${GREEN}${BOLD}✓ REVERSE ${proto^^} #${id} is CONNECTED! (${res#OK })${RESET}"
        else
            echo -e "  ${RED}${BOLD}✗ Reverse test failed: ${res}${RESET}"
        fi
    else
        echo ""
        if (( ${ach:-0} > 0 )); then
            echo -e "  ${GREEN}${BOLD}✓ IRAN Listener is CONNECTED! (${ach} channels/pool sockets active)${RESET}"
        else
            echo -e "  ${YELLOW}${BOLD}! IRAN Listener is UP on :${tport}, waiting for FOREIGN to connect...${RESET}"
        fi
    fi
}

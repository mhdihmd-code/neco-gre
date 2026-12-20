#!/bin/bash

get_ratio_banner_badge() {
    if [[ -f "$RATIO_CONF" ]] && systemctl is-active --quiet neco-ratio.service 2>/dev/null; then
        local r_role r_ip r_port r_mul r_cap r_if r_streams
        IFS='|' read -r r_role r_ip r_port r_mul r_cap r_if r_streams < "$RATIO_CONF"
        r_streams=${r_streams:-16}
        if [[ "$r_role" == "sender" ]]; then
            echo -e "${YELLOW}Ratio: ${r_mul}x/${r_cap}M/${r_streams}s${RESET}"
        else
            echo -e "${YELLOW}Ratio: SINK:${r_port}${RESET}"
        fi
    else
        echo -e "${DIM}Ratio: OFF${RESET}"
    fi
}

apply_ratio_firewall() {
    delete_rules_by_tag "neco-ratio" "exact"
    [[ -f "$RATIO_CONF" ]] || return 0
    local r_role r_ip r_port r_mul r_cap r_if r_streams
    IFS='|' read -r r_role r_ip r_port r_mul r_cap r_if r_streams < "$RATIO_CONF"
    [[ -z "$r_role" || -z "$r_port" ]] && return 0

    if [[ "$r_role" == "sink" ]]; then
        if [[ -n "$r_ip" && "$r_ip" != "any" && "$r_ip" != "0.0.0.0" ]]; then
            iptables -I INPUT 1 -s "$r_ip" -p tcp --dport "$r_port" -m comment --comment "neco-ratio" -j ACCEPT 2>/dev/null || true
        else
            iptables -I INPUT 1 -p tcp --dport "$r_port" -m comment --comment "neco-ratio" -j ACCEPT 2>/dev/null || true
        fi
    elif [[ "$r_role" == "sender" ]]; then
        iptables -t nat -I PREROUTING 1 -s "$r_ip" -p tcp --sport "$r_port" -m comment --comment "neco-ratio" -j RETURN 2>/dev/null || true
        iptables -I OUTPUT 1 -d "$r_ip" -p tcp --dport "$r_port" -m comment --comment "neco-ratio" -j ACCEPT 2>/dev/null || true
        iptables -I INPUT 1 -s "$r_ip" -p tcp --sport "$r_port" -m comment --comment "neco-ratio" -j ACCEPT 2>/dev/null || true
    fi
}

install_ratio_service() {
    [[ -f "$RATIO_CONF" ]] || return 1
    local r_role r_ip r_port r_mul r_cap r_if r_streams exec_cmd
    IFS='|' read -r r_role r_ip r_port r_mul r_cap r_if r_streams < "$RATIO_CONF"
    r_streams=${r_streams:-16}
    apply_kernel_limits

    if [[ "$r_role" == "sink" ]]; then
        exec_cmd="/usr/bin/env python3 ${RATIO_BIN} sink ${r_port} ${r_ip:-any}"
    else
        exec_cmd="/usr/bin/env python3 ${RATIO_BIN} sender ${r_ip} ${r_port} ${r_mul} ${r_cap} ${r_if} ${r_streams}"
    fi

    cat <<EOT > "$RATIO_SERVICE"
[Unit]
Description=Neco Smart TCP Fake Upload (Ratio Keeper)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${exec_cmd}
Restart=always
RestartSec=3
Nice=10

[Install]
WantedBy=multi-user.target
EOT

    apply_ratio_firewall
    systemctl daemon-reload >/dev/null 2>&1
    systemctl enable neco-ratio.service >/dev/null 2>&1
    systemctl restart neco-ratio.service >/dev/null 2>&1
}

show_ratio_status() {
    local svc_state="${RED}○ STOPPED${RESET}"
    systemctl is-active --quiet neco-ratio.service 2>/dev/null && svc_state="${GREEN}● RUNNING${RESET}"

    echo -e "  ${CYAN}╭─${RESET} ${BOLD}Smart TCP Fake Upload Status${RESET}  ${DIM}|${RESET}  ${svc_state}"
    if [[ ! -f "$RATIO_CONF" ]]; then
        echo -e "  ${CYAN}│${RESET}  ${DIM}Not configured yet • هنوز تنظیم نشده است${RESET}"
        echo -e "  ${CYAN}╰────────────────────────────────────────────────${RESET}"
        return
    fi

    local r_role r_ip r_port r_mul r_cap r_if r_streams
    IFS='|' read -r r_role r_ip r_port r_mul r_cap r_if r_streams < "$RATIO_CONF"
    r_streams=${r_streams:-16}

    if [[ "$r_role" == "sender" ]]; then
        echo -e "  ${CYAN}│${RESET}  ${BOLD}Role            :${RESET} ${CYAN}IRAN Sender${RESET}"
        echo -e "  ${CYAN}│${RESET}  ${BOLD}Target Sink     :${RESET} ${r_ip}:${r_port}   ${DIM}|   NIC: ${r_if}${RESET}"
        echo -e "  ${CYAN}│${RESET}  ${BOLD}Target / Cap    :${RESET} ${YELLOW}${r_mul}x${RESET}   ${DIM}|   Cap: ${GREEN}${r_cap} Mbps${DIM}   |   Streams: ${CYAN}${r_streams}${RESET}"
        if [[ -f "$RATIO_STATS" ]]; then
            local st f_mbps f_bytes s_rx s_tx s_rat t_rat a_str l_err
            st=$(awk -F= '$1=="status"{print $2}' "$RATIO_STATS")
            f_mbps=$(awk -F= '$1=="fake_mbps"{print $2}' "$RATIO_STATS")
            f_bytes=$(awk -F= '$1=="fake_bytes"{print $2}' "$RATIO_STATS")
            s_rx=$(awk -F= '$1=="session_rx"{print $2}' "$RATIO_STATS")
            s_tx=$(awk -F= '$1=="session_tx"{print $2}' "$RATIO_STATS")
            s_rat=$(awk -F= '$1=="session_ratio"{print $2}' "$RATIO_STATS")
            t_rat=$(awk -F= '$1=="total_ratio"{print $2}' "$RATIO_STATS")
            a_str=$(awk -F= '$1=="active_streams"{print $2}' "$RATIO_STATS")
            l_err=$(awk -F= '$1=="last_err"{print $2}' "$RATIO_STATS")
            echo -e "  ${CYAN}│${RESET}  ${BOLD}Live State      :${RESET} ${GREEN}${st:-?}${RESET}   ${DIM}|   Fake: ${YELLOW}${f_mbps:-0} Mbps${DIM}   |   Conns: ${GREEN}${a_str:-0}/${r_streams}${RESET}"
            echo -e "  ${CYAN}│${RESET}  ${BOLD}Session Traffic :${RESET} RX $(human_bytes "${s_rx:-0}") / TX $(human_bytes "${s_tx:-0}")  ${DIM}(Ratio: ${GREEN}${s_rat:-0}x${DIM})${RESET}"
            echo -e "  ${CYAN}│${RESET}  ${BOLD}Fake Sent / NIC :${RESET} $(human_bytes "${f_bytes:-0}")  ${DIM}|   Total NIC Ratio: ${YELLOW}${t_rat:-0}x${RESET}"
            [[ -n "$l_err" ]] && echo -e "  ${CYAN}│${RESET}  ${RED}Last Error      : ${l_err}${RESET}"
        fi
    else
        echo -e "  ${CYAN}│${RESET}  ${BOLD}Role            :${RESET} ${YELLOW}FOREIGN Sink${RESET}"
        echo -e "  ${CYAN}│${RESET}  ${BOLD}Listen Port     :${RESET} TCP ${GREEN}${r_port}${RESET}   ${DIM}|   Allow IRAN: ${r_ip}${RESET}"
        if [[ -f "$RATIO_STATS" ]]; then
            local st cli rx_b rx_m
            st=$(awk -F= '$1=="status"{print $2}' "$RATIO_STATS")
            cli=$(awk -F= '$1=="clients"{print $2}' "$RATIO_STATS")
            rx_b=$(awk -F= '$1=="rx_bytes"{print $2}' "$RATIO_STATS")
            rx_m=$(awk -F= '$1=="rx_mbps"{print $2}' "$RATIO_STATS")
            echo -e "  ${CYAN}│${RESET}  ${BOLD}Live State      :${RESET} ${GREEN}${st:-?}${RESET}   ${DIM}|   Clients: ${cli:-0}   |   Speed: ${YELLOW}${rx_m:-0} Mbps${RESET}"
            echo -e "  ${CYAN}│${RESET}  ${BOLD}Total Received  :${RESET} $(human_bytes "${rx_b:-0}")"
        fi
    fi
    echo -e "  ${CYAN}╰────────────────────────────────────────────────${RESET}"
}

manage_fake_upload() {
    while true; do
        section_header "Smart TCP Fake Upload • Ratio Keeper" "مدیریت هوشمند نسبت آپلود به دانلود روی TCP"
        show_ratio_status
        echo ""
        echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Setup IRAN Sender${RESET}"
        echo -e "   ${YELLOW}${BOLD}2${RESET} ▸ ${BOLD}Setup FOREIGN Sink${RESET}"
        echo -e "   ${GREEN}${BOLD}3${RESET} ▸ ${BOLD}Edit Ratio / Speed Cap / Streams${RESET}"
        echo -e "   ${CYAN}${BOLD}4${RESET} ▸ ${BOLD}Refresh Status & Logs${RESET}"
        echo -e "   ${RED}${BOLD}5${RESET} ▸ ${BOLD}Stop & Disable Fake Upload${RESET}"
        echo -e "   ${DIM}${BOLD}0${RESET} ▸ ${DIM}Back${RESET}"
        read -p "  Select [0-5]: " R_OPT

        case "$R_OPT" in
            1)
                read -p "  FOREIGN Sink IP: " IN_FO; IN_FO=${IN_FO// /}
                [[ -z "$IN_FO" ]] && continue
                read -p "  Sink TCP Port [default: 19500]: " IN_PORT; IN_PORT=${IN_PORT:-19500}
                read -p "  Target Ratio TX/RX [default: 10]: " IN_RATIO; IN_RATIO=${IN_RATIO:-10}
                read -p "  Max Speed Cap Mbps [default: 200]: " IN_CAP; IN_CAP=${IN_CAP:-200}
                read -p "  Parallel Streams [1-64, default: 16]: " IN_STR; IN_STR=${IN_STR:-16}
                local det_if=$(ip -4 route get "$IN_FO" 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1)
                [[ -z "$det_if" ]] && det_if=$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')
                read -p "  WAN Interface [default: ${det_if}]: " IN_IF; IN_IF=${IN_IF:-$det_if}
                echo "sender|${IN_FO}|${IN_PORT}|${IN_RATIO}|${IN_CAP}|${IN_IF}|${IN_STR}" > "$RATIO_CONF"
                install_ratio_service; sleep 1
                echo -e "${GREEN}  ✓ Sender started.${RESET}"
                ;;
            2)
                read -p "  Listen TCP Port [default: 19500]: " IN_PORT; IN_PORT=${IN_PORT:-19500}
                read -p "  Allowed IRAN IP [default: any]: " IN_IR; IN_IR=${IN_IR:-any}
                echo "sink|${IN_IR}|${IN_PORT}|0|0|none|0" > "$RATIO_CONF"
                install_ratio_service; sleep 0.8
                echo -e "${GREEN}  ✓ Sink active on TCP :${IN_PORT}.${RESET}"
                ;;
            3)
                [[ -f "$RATIO_CONF" ]] || continue
                local r_role r_ip r_port r_mul r_cap r_if r_streams
                IFS='|' read -r r_role r_ip r_port r_mul r_cap r_if r_streams < "$RATIO_CONF"
                [[ "$r_role" != "sender" ]] && continue
                read -p "  New Ratio [current: ${r_mul}]: " NEW_R; NEW_R=${NEW_R:-$r_mul}
                read -p "  New Speed Cap Mbps [current: ${r_cap}]: " NEW_C; NEW_C=${NEW_C:-$r_cap}
                read -p "  New Streams 1-64 [current: ${r_streams:-16}]: " NEW_S; NEW_S=${NEW_S:-${r_streams:-16}}
                echo "sender|${r_ip}|${r_port}|${NEW_R}|${NEW_C}|${r_if}|${NEW_S}" > "$RATIO_CONF"
                install_ratio_service; sleep 1
                echo -e "${GREEN}  ✓ Updated.${RESET}"
                ;;
            4) journalctl -u neco-ratio.service -n 8 --no-pager 2>/dev/null || true ;;
            5)
                systemctl stop neco-ratio.service >/dev/null 2>&1 || true
                systemctl disable neco-ratio.service >/dev/null 2>&1 || true
                rm -f "$RATIO_SERVICE" "$RATIO_CONF" "$RATIO_STATS"
                delete_rules_by_tag "neco-ratio" "exact"
                systemctl daemon-reload >/dev/null 2>&1 || true
                echo -e "${GREEN}  ✓ Removed.${RESET}"
                ;;
            0|"") return ;;
        esac
    done
}

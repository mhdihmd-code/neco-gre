#!/usr/bin/env bash
set -euo pipefail

if [[ "$then
        read -p "  4) FOREIGN Server IP [پیش‌فرض: ${def_fo}]: " IP_FO
        IP_FO=$(sanitize "${IP_FO:-$def_fo}")
    else
        read -p "  4) FOREIGN Server IP: " IP_FO
        IP_FO=$(sanitize "$IP_FO")
    fi

    [[ -z "$IP_IR" || -z "$IP_FO" ]] && { echo -e "${RED}  ✗ آی‌پی‌ها نباید خالی باشند.${RESET}"; return; }

    echo ""
    echo -e "  ${BOLD}5) فوروارد مود (Forward Mode):${RESET}"
    echo -e "   ${GREEN}${BOLD}1${RESET} ▸ ${BOLD}Masquerade${RESET} ${DIM}• پیش‌فرض (ساده و پایدار)${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}Real IP${RESET}    ${DIM}• حفظ آی‌پی واقعی کاربر (سازگار با چند ایران به یک خارج)${RESET}"
    read -p "  Select [1-2, default: 1]: " M_OPT
    local MODE="masquerade"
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
            read -p "  6) پورت‌های فوروارد (دستی؛ مثال: 443 یا 443,8443 یا 10000:20000): " IN_P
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

list_tunnels() {
    section_header "Tunnel List" "لیست تانل‌های ثبت‌شده روی این سرور"
    if [[ ! -s "$CONF_FILE" ]]; then
        echo -e "${YELLOW}  [!] هیچ تانلی ثبت نشده است.${RESET}"
        return 1
    fi

    local id role ip_ir ip_fo ports mode _extra subnet st count=0
    while IFS='|' read -r id role ip_ir ip_fo ports mode _extra; do
        [[ -z "$id" || "$id" == \#* ]] && continue
        mode=$(normalize_mode "$mode" "${_extra:-}")
        subnet=$(get_subnet "$id")
        ip link show "neco-${id}" >/dev/null 2>&1 && st="${GREEN}● UP${RESET}" || st="${RED}○ DOWN${RESET}"
        echo -e "  ${CYAN}╭─${RESET} ${BOLD}Tunnel #${id}${RESET} ${DIM}(neco-${id})${RESET}  |  ${YELLOW}${role^^}${RESET}  |  ${st}"
        echo -e "  ${CYAN}│${RESET}  Public: ${ip_ir} ⇄ ${ip_fo}"
        echo -e "  ${CYAN}│${RESET}  Local : ${CYAN}${subnet}.0/30${RESET} ${DIM}(IR: ${subnet}.2 ⇄ FO: ${subnet}.1)${RESET}"
        echo -e "  ${CYAN}│${RESET}  Mode  : ${GREEN}${mode}${RESET}  ${DIM}|  Ports: ${ports}${RESET}"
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
    local id role ip_ir ip_fo ports mode _extra
    IFS='|' read -r id role ip_ir ip_fo ports mode _extra <<< "$(grep "^${TID}|" "$CONF_FILE" | head -n1)"
    mode=$(normalize_mode "$mode" "${_extra:-}")
    print_peer_setup_cmd "$id" "$role" "$ip_ir" "$ip_fo" "$mode" 0
    pause_enter
}

bulk_update() {
    section_header "Bulk Update" "تغییر دسته‌ای IP سرور ایران/خارج و Forward Mode روی همه تانل‌ها"
    [[ ! -s "$CONF_FILE" ]] && { echo -e "${YELLOW}  [!] هیچ تانلی برای آپدیت وجود ندارد.${RESET}"; return; }

    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Change IRAN IP (All)${RESET}      ${DIM}• تغییر IP سرور ایران روی همه تانل‌ها${RESET}"
    echo -e "   ${YELLOW}${BOLD}2${RESET} ▸ ${BOLD}Change FOREIGN IP (All)${RESET}   ${DIM}• تغییر IP سرور خارج روی همه تانل‌ها${RESET}"
    echo -e "   ${GREEN}${BOLD}3${RESET} ▸ ${BOLD}Change Forward Mode (All)${RESET} ${DIM}• تغییر دسته‌ای masquerade / realip${RESET}"
    echo -e "   ${BLUE}${BOLD}4${RESET} ▸ ${BOLD}Rebuild All Tunnels${RESET}        ${DIM}• ری‌استارت و اعمال مجدد همه تانل‌ها${RESET}"
    echo -e "   ${DIM}${BOLD}0${RESET} ▸ ${DIM}Back${RESET}"
    read -p "  Select [0-4]: " B_OPT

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
        read -p "  دستورهای آپدیت خودکار برای سرور(های) مقابل نمایش داده شوند؟ [Y/n]: " SC
        if [[ "$SC" != "n" && "$SC" != "N" ]]; then
            while IFS='|' read -r id role ip_ir ip_fo ports mode _extra; do
                [[ -z "$id" || "$id" == \#* ]] && continue
                mode=$(normalize_mode "$mode" "${_extra:-}")
                print_peer_setup_cmd "$id" "$role" "$ip_ir" "$ip_fo" "$mode" 1
            done < "$CONF_FILE"
            pause_enter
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

    local id role ip_ir ip_fo ports mode _extra
    IFS='|' read -r id role ip_ir ip_fo ports mode _extra <<< "$(grep "^${TID}|" "$CONF_FILE" | head -n1)"
    mode=$(normalize_mode "$mode" "${_extra:-}")

    echo ""
    read -p "  New IRAN IP [current: ${ip_ir}]: " n_ir
    read -p "  New FOREIGN IP [current: ${ip_fo}]: " n_fo
    echo -e "   ${GREEN}1${RESET} ▸ masquerade   ${CYAN}2${RESET} ▸ realip   ${DIM}(Enter = بدون تغییر: ${mode})${RESET}"
    read -p "  Forward Mode: " n_m
    local n_ports="$ports"
    if [[ "$role" == "iran" ]]; then
        read -p "  New Ports (دستی؛ مثال: 443,8443 یا 10000:20000) [current: ${ports}]: " np
        if [[ -n "$(sanitize "$np")" ]]; then
            n_ports=$(sanitize "$np")
            if ! valid_ports_spec "$n_ports"; then
                echo -e "${RED}  ✗ فرمت پورت نامعتبر است (حالت all وجود ندارد).${RESET}"; return
            fi
        fi
    fi

    ip_ir=$(sanitize "${n_ir:-$ip_ir}")
    ip_fo=$(sanitize "${n_fo:-$ip_fo}")
    [[ "$n_m" == "1" ]] && mode="masquerade"
    [[ "$n_m" == "2" ]] && mode="realip"

    save_tunnel_row "$id" "$role" "$ip_ir" "$ip_fo" "$n_ports" "$mode"
    start_tunnel_runtime "$id" "$role" "$ip_ir" "$ip_fo" "$n_ports" "$mode"
    rebuild_nat
    echo -e "${GREEN}  ✓ تانل #${id} ویرایش و مجدداً اعمال شد.${RESET}"
    print_peer_setup_cmd "$id" "$role" "$ip_ir" "$ip_fo" "$mode" 1
    pause_enter
}

test_tunnel() {
    list_tunnels || return
    read -p "  Enter Tunnel ID to ping: " TID
    TID=$(sanitize "$TID")
    if ! grep -q "^${TID}|" "$CONF_FILE"; then
        echo -e "${RED}  ✗ تانل پیدا نشد.${RESET}"; return
    fi
    local id role ip_ir ip_fo ports mode _extra subnet peer_ip
    IFS='|' read -r id role ip_ir ip_fo ports mode _extra <<< "$(grep "^${TID}|" "$CONF_FILE" | head -n1)"
    subnet=$(get_subnet "$id")
    peer_ip="${subnet}.1"
    [[ "$role" == "foreign" ]] && peer_ip="${subnet}.2"

    echo -e "${CYAN}  [*] Pinging ${peer_ip} via neco-${TID}...${RESET}"
    ping -c 3 -W 2 "$peer_ip" && echo -e "\n${GREEN}${BOLD}  ✓ اتصال برقرار است!${RESET}" || echo -e "\n${RED}${BOLD}  ✗ پاسخی دریافت نشد.${RESET}"
    pause_enter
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
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Add New Tunnel${RESET}          ${DIM}• ساخت تانل جدید + لینک نصب خودکار سرور مقابل${RESET}"
    echo -e "   ${GREEN}${BOLD}2${RESET} ▸ ${BOLD}Bulk Update${RESET}             ${DIM}• تغییر دسته‌ای IP ایران/خارج و Forward Mode${RESET}"
    echo -e "   ${MAGENTA}${BOLD}3${RESET} ▸ ${BOLD}Peer Setup Link${RESET}         ${DIM}• دریافت مجدد دستور نصب تک‌خطی سرور مقابل${RESET}"
    echo -e "   ${CYAN}${BOLD}4${RESET} ▸ ${BOLD}Edit Single Tunnel${RESET}      ${DIM}• ویرایش تکی یک تانل (IP، پورت، مود)${RESET}"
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
        5) list_tunnels; pause_enter ;;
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

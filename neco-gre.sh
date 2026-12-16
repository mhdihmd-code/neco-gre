#!/bin/bash

CYAN=$(tput setaf 6)
YELLOW=$(tput setaf 3)
GREEN=$(tput setaf 2)
RED=$(tput setaf 1)
RESET=$(tput sgr0)

CONFIG_DIR="/etc/neco-gre"
CONFIG_FILE="$CONFIG_DIR/tunnels.conf"
BIN_PATH="/usr/local/bin/neco-gre"
SERVICE_FILE="/etc/systemd/system/neco-gre.service"

mkdir -p "$CONFIG_DIR"
touch "$CONFIG_FILE"

show_banner() {
    echo -e "${CYAN}"
    echo "===================================="
    echo "   GitHub: neco"
    echo "   GRE Tunnel Setup Script"
    echo "===================================="
    echo -e "${RESET}"
}

get_subnet_octet() {
    local id=$1
    echo $((29 + id))
}

rebuild_nat() {
    # Remove only previous neco tunnel PREROUTING rules (132.168.x.x)
    iptables -t nat -S PREROUTING 2>/dev/null | grep "132\.168\." | sed 's/^-A /-D /' | while read -r rule; do
        iptables -t nat $rule 2>/dev/null
    done

    # Remove only previous neco POSTROUTING MASQUERADE rules
    iptables -t nat -S POSTROUTING 2>/dev/null | grep -E "^-A POSTROUTING (-o neco-[0-9]+ )?-j MASQUERADE$" | sed 's/^-A /-D /' | while read -r rule; do
        iptables -t nat $rule 2>/dev/null
    done

    local has_iran=0
    local has_masq=0
    local has_realip=0

    while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode; do
        [[ -z "$id" ]] && continue
        fwd_mode=${fwd_mode:-masquerade}

        if [[ "$loc" == "1" ]]; then
            has_iran=1
            local octet=$(get_subnet_octet "$id")
            local IRAN_TUN_IP="132.168.${octet}.2"
            local FOREIGN_TUN_IP="132.168.${octet}.1"
            ssh_port=${ssh_port:-22}

            if [[ "$fwd_mode" == "realip" ]]; then
                has_realip=1
            else
                has_masq=1
            fi

            if [[ "$ports" == "all" || -z "$ports" ]]; then
                iptables -t nat -A PREROUTING -p tcp --dport "$ssh_port" -j DNAT --to-destination "$IRAN_TUN_IP"
                iptables -t nat -A PREROUTING -j DNAT --to-destination "$FOREIGN_TUN_IP"
            else
                IFS=',' read -ra PORT_ARR <<< "${ports// /}"
                for p in "${PORT_ARR[@]}"; do
                    [[ -z "$p" ]] && continue
                    iptables -t nat -A PREROUTING -p tcp --dport "$p" -j DNAT --to-destination "$FOREIGN_TUN_IP"
                    iptables -t nat -A PREROUTING -p udp --dport "$p" -j DNAT --to-destination "$FOREIGN_TUN_IP"
                done
            fi
        fi
    done < "$CONFIG_FILE"

    if [[ "$has_iran" == "1" ]]; then
        sysctl net.ipv4.ip_forward=1 >/dev/null
        if [[ "$has_masq" == "1" && "$has_realip" == "0" ]]; then
            iptables -t nat -A POSTROUTING -j MASQUERADE
        elif [[ "$has_masq" == "1" && "$has_realip" == "1" ]]; then
            while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode; do
                [[ -z "$id" ]] && continue
                fwd_mode=${fwd_mode:-masquerade}
                if [[ "$loc" == "1" && "$fwd_mode" == "masquerade" ]]; then
                    iptables -t nat -A POSTROUTING -o "neco-${id}" -j MASQUERADE
                fi
            done < "$CONFIG_FILE"
        fi
    fi
}

apply_single_tunnel() {
    local id=$1
    local loc=$2
    local IP_IRAN=$3
    local IP_FOREIGN=$4
    local fwd_mode=${5:-masquerade}

    local TUN_NAME="neco-${id}"
    local octet=$(get_subnet_octet "$id")
    local IRAN_TUN_IP="132.168.${octet}.2"
    local FOREIGN_TUN_IP="132.168.${octet}.1"
    local TABLE_ID=$((1000 + id))

    sudo ip tunnel del "$TUN_NAME" 2>/dev/null
    sudo ip rule del from "$FOREIGN_TUN_IP" table "$TABLE_ID" 2>/dev/null
    sudo ip route flush table "$TABLE_ID" 2>/dev/null

    if [[ "$loc" == "1" ]]; then
        echo "[*] Running config for IRAN server ($TUN_NAME | mode: $fwd_mode)..."
        # sudo iptables -t mangle -A POSTROUTING -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1380
        # sudo ip link set dev eth0 mtu 1476
        sudo ip tunnel add "$TUN_NAME" mode gre local "$IP_IRAN" remote "$IP_FOREIGN" ttl 255
        sudo ip link set "$TUN_NAME" up
        sudo ip addr add "${IRAN_TUN_IP}/30" dev "$TUN_NAME"
        sysctl net.ipv4.ip_forward=1
    elif [[ "$loc" == "2" ]]; then
        echo "[*] Running config for FOREIGN server ($TUN_NAME | mode: $fwd_mode)..."
        sudo ip tunnel add "$TUN_NAME" mode gre local "$IP_FOREIGN" remote "$IP_IRAN" ttl 255
        sudo ip link set "$TUN_NAME" up
        sudo ip addr add "${FOREIGN_TUN_IP}/30" dev "$TUN_NAME"
        sudo iptables -C INPUT --proto icmp -j DROP 2>/dev/null || sudo iptables -A INPUT --proto icmp -j DROP

        if [[ "$fwd_mode" == "realip" ]]; then
            sudo sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null
            sudo sysctl -w "net.ipv4.conf.${TUN_NAME}.rp_filter=0" >/dev/null
            sudo ip route replace default via "$IRAN_TUN_IP" dev "$TUN_NAME" table "$TABLE_ID"
            sudo ip rule add from "$FOREIGN_TUN_IP" table "$TABLE_ID"
        fi
    fi
}

apply_all_tunnels() {
    while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode; do
        [[ -z "$id" ]] && continue
        fwd_mode=${fwd_mode:-masquerade}
        apply_single_tunnel "$id" "$loc" "$ip_ir" "$ip_fo" "$fwd_mode"
    done < "$CONFIG_FILE"
    rebuild_nat
    echo -e "${GREEN}[+] All tunnels applied successfully.${RESET}"
}

setup_persistence() {
    local CURRENT_SCRIPT
    CURRENT_SCRIPT=$(realpath "$0" 2>/dev/null || echo "$0")

    if [[ -f "$CURRENT_SCRIPT" && "$CURRENT_SCRIPT" != "$BIN_PATH" ]]; then
        cp -f "$CURRENT_SCRIPT" "$BIN_PATH" 2>/dev/null
        chmod +x "$BIN_PATH" 2>/dev/null
    fi

    if [[ -f "$BIN_PATH" ]] && command -v systemctl >/dev/null 2>&1; then
        cat <<EOF > "$SERVICE_FILE"
[Unit]
Description=Neco GRE Tunnel Persistence Service
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$BIN_PATH --restore
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload >/dev/null 2>&1
        systemctl enable neco-gre.service >/dev/null 2>&1
    fi
}

add_tunnel() {
    echo -e "${YELLOW}--- Add New Tunnel ---${RESET}"
    if [[ -s "$CONFIG_FILE" ]]; then
        echo -n "Existing Tunnel IDs: "
        awk -F'|' 'NF{printf "%s ", $1}' "$CONFIG_FILE"
        echo ""
    fi

    read -p "Enter Tunnel ID (1-224): " TUN_ID
    if ! [[ "$TUN_ID" =~ ^[1-9][0-9]*$ ]] || (( TUN_ID > 224 )); then
        echo -e "${RED}[!] Invalid Tunnel ID. Please enter a number between 1 and 224.${RESET}"
        return
    fi

    if grep -q "^${TUN_ID}|" "$CONFIG_FILE"; then
        echo -e "${RED}[!] Tunnel ID ${TUN_ID} already exists. Choose a different ID or delete it first.${RESET}"
        return
    fi

    local octet=$(get_subnet_octet "$TUN_ID")
    echo -e "${CYAN}[*] Interface: neco-${TUN_ID} | Subnet: 132.168.${octet}.0/30${RESET}"

    echo "Select server location:"
    echo "1 - IRAN"
    echo "2 - FOREIGN"
    read -p "Enter 1 or 2: " LOCATION

    if [[ "$LOCATION" != "1" && "$LOCATION" != "2" ]]; then
        echo -e "${RED}[!] Invalid selection. Please enter 1 or 2.${RESET}"
        return
    fi

    read -p "Enter IRAN server IP: " IP_IRAN
    read -p "Enter FOREIGN server IP: " IP_FOREIGN

    echo "Select Forward Mode:"
    echo "1 - Masquerade (Default)"
    echo "2 - Real IP"
    read -p "Enter 1 or 2 [default: 1]: " MODE_OPT
    local FWD_MODE="masquerade"
    if [[ "$MODE_OPT" == "2" ]]; then
        FWD_MODE="realip"
    fi

    local PORTS="all"
    local SSH_PORT="22"

    if [[ "$LOCATION" == "1" ]]; then
        read -p "Enter ports to forward (e.g. 443,8443 or 1000:2000) [default: all]: " INPUT_PORTS
        PORTS=${INPUT_PORTS:-all}
        PORTS=${PORTS// /}
        if [[ "$PORTS" == "all" ]]; then
            read -p "Enter SSH port to keep on IRAN [default: 22]: " INPUT_SSH
            SSH_PORT=${INPUT_SSH:-22}
        fi
    fi

    echo "${TUN_ID}|${LOCATION}|${IP_IRAN}|${IP_FOREIGN}|${PORTS}|${SSH_PORT}|${FWD_MODE}" >> "$CONFIG_FILE"
    apply_single_tunnel "$TUN_ID" "$LOCATION" "$IP_IRAN" "$IP_FOREIGN" "$FWD_MODE"
    rebuild_nat
    setup_persistence
    echo -e "${GREEN}[+] Tunnel neco-${TUN_ID} created and active (Mode: ${FWD_MODE} | Auto-Start on Reboot: Enabled).${RESET}"
}

list_tunnels() {
    echo -e "${CYAN}--- Configured Tunnels ---${RESET}"
    if [[ ! -s "$CONFIG_FILE" ]]; then
        echo "No tunnels configured."
        return 1
    fi
    printf "%-4s %-8s %-8s %-16s %-16s %-18s %-11s %-10s\n" "ID" "IFACE" "ROLE" "IRAN IP" "FOREIGN IP" "TUNNEL SUBNET" "MODE" "PORTS"
    echo "--------------------------------------------------------------------------------------------------"
    while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode; do
        [[ -z "$id" ]] && continue
        fwd_mode=${fwd_mode:-masquerade}
        local role="FOREIGN"
        [[ "$loc" == "1" ]] && role="IRAN"
        local octet=$(get_subnet_octet "$id")
        printf "%-4s %-8s %-8s %-16s %-16s %-18s %-11s %-10s\n" "$id" "neco-$id" "$role" "$ip_ir" "$ip_fo" "132.168.${octet}.0/30" "$fwd_mode" "$ports"
    done < "$CONFIG_FILE"
    echo ""
    return 0
}

edit_ports() {
    list_tunnels || return
    read -p "Enter Tunnel ID to edit ports: " TARGET_ID
    if ! grep -q "^${TARGET_ID}|" "$CONFIG_FILE"; then
        echo -e "${RED}[!] Tunnel ID $TARGET_ID not found.${RESET}"
        return
    fi

    local line=$(grep "^${TARGET_ID}|" "$CONFIG_FILE")
    IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode <<< "$line"
    fwd_mode=${fwd_mode:-masquerade}

    if [[ "$loc" != "1" ]]; then
        echo -e "${YELLOW}[!] Port forwarding rules are only configured on the IRAN server.${RESET}"
        return
    fi

    echo "Current ports for neco-${id}: ${YELLOW}${ports}${RESET} (SSH port: ${ssh_port})"
    echo "1 - Set / Replace ports (e.g. 443,8443 or 1000:2000 or all)"
    echo "2 - Add port(s) to current list"
    echo "3 - Remove port(s) from current list"
    echo "4 - Change excluded SSH port (when mode is all)"
    read -p "Select option: " P_OPT

    case "$P_OPT" in
        1)
            read -p "Enter new ports (or 'all'): " NEW_PORTS
            NEW_PORTS=${NEW_PORTS// /}
            [[ -z "$NEW_PORTS" ]] && return
            ports="$NEW_PORTS"
            ;;
        2)
            read -p "Enter port(s) to add (comma-separated): " ADD_PORTS
            ADD_PORTS=${ADD_PORTS// /}
            [[ -z "$ADD_PORTS" ]] && return
            if [[ "$ports" == "all" ]]; then
                ports="$ADD_PORTS"
            else
                ports="${ports},${ADD_PORTS}"
            fi
            ;;
        3)
            if [[ "$ports" == "all" ]]; then
                echo -e "${YELLOW}[!] Tunnel is currently set to 'all'. Use option 1 to set specific ports.${RESET}"
                return
            fi
            read -p "Enter port(s) to remove (comma-separated): " REM_PORTS
            REM_PORTS=${REM_PORTS// /}
            IFS=',' read -ra CUR_ARR <<< "$ports"
            IFS=',' read -ra REM_ARR <<< "$REM_PORTS"
            local updated=()
            for cp in "${CUR_ARR[@]}"; do
                local remove=0
                for rp in "${REM_ARR[@]}"; do
                    [[ "$cp" == "$rp" ]] && remove=1
                done
                [[ "$remove" == "0" ]] && updated+=("$cp")
            done
            if [[ ${#updated[@]} -eq 0 ]]; then
                ports="all"
            else
                ports=$(IFS=','; echo "${updated[*]}")
            fi
            ;;
        4)
            read -p "Enter new SSH port [current: $ssh_port]: " NEW_SSH
            [[ -n "$NEW_SSH" ]] && ssh_port="$NEW_SSH"
            ;;
        *)
            echo -e "${RED}[!] Invalid option.${RESET}"
            return
            ;;
    esac

    local TMP_FILE=$(mktemp)
    while IFS='|' read -r c_id c_loc c_ir c_fo c_ports c_ssh c_mode; do
        [[ -z "$c_id" ]] && continue
        c_mode=${c_mode:-masquerade}
        if [[ "$c_id" == "$TARGET_ID" ]]; then
            echo "${c_id}|${c_loc}|${c_ir}|${c_fo}|${ports}|${ssh_port}|${c_mode}" >> "$TMP_FILE"
        else
            echo "${c_id}|${c_loc}|${c_ir}|${c_fo}|${c_ports}|${c_ssh}|${c_mode}" >> "$TMP_FILE"
        fi
    done < "$CONFIG_FILE"
    mv "$TMP_FILE" "$CONFIG_FILE"

    rebuild_nat
    echo -e "${GREEN}[+] Ports updated for neco-${TARGET_ID} -> ${ports}${RESET}"
}

edit_forward_mode() {
    list_tunnels || return
    read -p "Enter Tunnel ID to edit Forward Mode (or 'all' for all tunnels): " TARGET_ID

    if [[ "$TARGET_ID" != "all" ]] && ! grep -q "^${TARGET_ID}|" "$CONFIG_FILE"; then
        echo -e "${RED}[!] Tunnel ID $TARGET_ID not found.${RESET}"
        return
    fi

    echo "Select new Forward Mode:"
    echo "1 - Masquerade (Default)"
    echo "2 - Real IP"
    read -p "Enter 1 or 2: " M_OPT

    local NEW_MODE=""
    if [[ "$M_OPT" == "1" ]]; then
        NEW_MODE="masquerade"
    elif [[ "$M_OPT" == "2" ]]; then
        NEW_MODE="realip"
    else
        echo -e "${RED}[!] Invalid selection.${RESET}"
        return
    fi

    local TMP_FILE=$(mktemp)
    while IFS='|' read -r c_id c_loc c_ir c_fo c_ports c_ssh c_mode; do
        [[ -z "$c_id" ]] && continue
        c_mode=${c_mode:-masquerade}
        if [[ "$TARGET_ID" == "all" || "$c_id" == "$TARGET_ID" ]]; then
            echo "${c_id}|${c_loc}|${c_ir}|${c_fo}|${c_ports}|${c_ssh}|${NEW_MODE}" >> "$TMP_FILE"
        else
            echo "${c_id}|${c_loc}|${c_ir}|${c_fo}|${c_ports}|${c_ssh}|${c_mode}" >> "$TMP_FILE"
        fi
    done < "$CONFIG_FILE"
    mv "$TMP_FILE" "$CONFIG_FILE"

    if [[ "$TARGET_ID" == "all" ]]; then
        apply_all_tunnels
    else
        local line=$(grep "^${TARGET_ID}|" "$CONFIG_FILE")
        IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode <<< "$line"
        apply_single_tunnel "$id" "$loc" "$ip_ir" "$ip_fo" "$fwd_mode"
        rebuild_nat
    fi

    echo -e "${GREEN}[+] Forward mode updated to '${NEW_MODE}'.${RESET}"
}

bulk_update() {
    list_tunnels || return
    echo -e "${YELLOW}--- Bulk Update (Change IP) ---${RESET}"
    echo "1 - Change IRAN IP"
    echo "2 - Change FOREIGN IP"
    read -p "Select option (1 or 2): " B_OPT

    if [[ "$B_OPT" != "1" && "$B_OPT" != "2" ]]; then
        echo -e "${RED}[!] Invalid option.${RESET}"
        return
    fi

    read -p "Enter Tunnel ID to update (or 'all' for all tunnels): " TARGET_ID
    if [[ "$TARGET_ID" != "all" ]] && ! grep -q "^${TARGET_ID}|" "$CONFIG_FILE"; then
        echo -e "${RED}[!] Tunnel ID $TARGET_ID not found.${RESET}"
        return
    fi

    local CURRENT_HINT=""
    if [[ "$TARGET_ID" != "all" ]]; then
        local cur_line=$(grep "^${TARGET_ID}|" "$CONFIG_FILE")
        IFS='|' read -r _ _ cur_ir cur_fo _ _ _ <<< "$cur_line"
        if [[ "$B_OPT" == "1" ]]; then
            CURRENT_HINT=" [current: ${cur_ir}]"
        else
            CURRENT_HINT=" [current: ${cur_fo}]"
        fi
    fi

    local NEW_IP=""
    if [[ "$B_OPT" == "1" ]]; then
        read -p "Enter NEW IRAN IP${CURRENT_HINT}: " NEW_IP
    else
        read -p "Enter NEW FOREIGN IP${CURRENT_HINT}: " NEW_IP
    fi

    NEW_IP=${NEW_IP// /}
    if [[ -z "$NEW_IP" ]]; then
        echo -e "${RED}[!] IP cannot be empty.${RESET}"
        return
    fi

    local TMP_FILE=$(mktemp)
    while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode; do
        [[ -z "$id" ]] && continue
        fwd_mode=${fwd_mode:-masquerade}
        if [[ "$TARGET_ID" == "all" || "$id" == "$TARGET_ID" ]]; then
            if [[ "$B_OPT" == "1" ]]; then
                echo "${id}|${loc}|${NEW_IP}|${ip_fo}|${ports}|${ssh_port}|${fwd_mode}" >> "$TMP_FILE"
            else
                echo "${id}|${loc}|${ip_ir}|${NEW_IP}|${ports}|${ssh_port}|${fwd_mode}" >> "$TMP_FILE"
            fi
        else
            echo "${id}|${loc}|${ip_ir}|${ip_fo}|${ports}|${ssh_port}|${fwd_mode}" >> "$TMP_FILE"
        fi
    done < "$CONFIG_FILE"
    mv "$TMP_FILE" "$CONFIG_FILE"

    if [[ "$TARGET_ID" == "all" ]]; then
        apply_all_tunnels
    else
        local updated_line=$(grep "^${TARGET_ID}|" "$CONFIG_FILE")
        IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode <<< "$updated_line"
        apply_single_tunnel "$id" "$loc" "$ip_ir" "$ip_fo" "$fwd_mode"
        rebuild_nat
    fi

    if [[ "$B_OPT" == "1" ]]; then
        echo -e "${GREEN}[+] IRAN IP updated to ${NEW_IP} for target: ${TARGET_ID}.${RESET}"
    else
        echo -e "${GREEN}[+] FOREIGN IP updated to ${NEW_IP} for target: ${TARGET_ID}.${RESET}"
    fi
}

delete_tunnel() {
    list_tunnels || return
    read -p "Enter Tunnel ID to delete (or 'all' to delete all): " DEL_ID
    if [[ "$DEL_ID" == "all" ]]; then
        while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode; do
            [[ -z "$id" ]] && continue
            local octet=$(get_subnet_octet "$id")
            local TABLE_ID=$((1000 + id))
            sudo ip tunnel del "neco-${id}" 2>/dev/null
            sudo ip rule del from "132.168.${octet}.1" table "$TABLE_ID" 2>/dev/null
            sudo ip route flush table "$TABLE_ID" 2>/dev/null
        done < "$CONFIG_FILE"
        > "$CONFIG_FILE"
        rebuild_nat
        echo -e "${GREEN}[+] All neco tunnels removed.${RESET}"
    else
        if ! grep -q "^${DEL_ID}|" "$CONFIG_FILE"; then
            echo -e "${RED}[!] Tunnel ID $DEL_ID not found.${RESET}"
            return
        fi
        local octet=$(get_subnet_octet "$DEL_ID")
        local TABLE_ID=$((1000 + DEL_ID))
        sudo ip tunnel del "neco-${DEL_ID}" 2>/dev/null
        sudo ip rule del from "132.168.${octet}.1" table "$TABLE_ID" 2>/dev/null
        sudo ip route flush table "$TABLE_ID" 2>/dev/null
        grep -v "^${DEL_ID}|" "$CONFIG_FILE" > "${CONFIG_FILE}.tmp"
        mv "${CONFIG_FILE}.tmp" "$CONFIG_FILE"
        rebuild_nat
        echo -e "${GREEN}[+] Tunnel neco-${DEL_ID} deleted.${RESET}"
    fi
}

# Handle boot restore execution
if [[ "$1" == "--restore" ]]; then
    apply_all_tunnels
    exit 0
fi

# Ensure systemd service is installed and enabled automatically
setup_persistence

while true; do
    show_banner
    echo "1 - Add New Tunnel (IRAN / FOREIGN)"
    echo "2 - Edit Tunnel Ports"
    echo "3 - Edit Forward Mode (Masquerade / Real IP)"
    echo "4 - Bulk Update (Change IRAN / FOREIGN IP)"
    echo "5 - List Tunnels"
    echo "6 - Delete Tunnel"
    echo "0 - Exit"
    read -p "Select an option: " CHOICE

    case "$CHOICE" in
        1) add_tunnel ;;
        2) edit_ports ;;
        3) edit_forward_mode ;;
        4) bulk_update ;;
        5) list_tunnels ;;
        6) delete_tunnel ;;
        0) exit 0 ;;
        *) echo -e "${RED}[!] Invalid selection.${RESET}" ;;
    esac
    echo ""
done

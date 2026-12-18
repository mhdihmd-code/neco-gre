#!/usr/bin/env bash
set -e

if [[ "$(id -u)" -ne 0 ]]; then
    echo "Please run as root (sudo -i)"
    exit 1
fi

mkdir -p /usr/local/bin /etc/neco-gre /etc/sysctl.d

cat << 'SCRIPT_EOF' > /usr/local/bin/neco-gre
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
BIN_PATH="/usr/local/bin/neco-gre"
SERVICE_FILE="/etc/systemd/system/neco-gre.service"
SYSCTL_FILE="/etc/sysctl.d/99-neco-bbr.conf"

mkdir -p "$CONFIG_DIR" /etc/sysctl.d
touch "$CONFIG_FILE"

show_banner() {
    local total_tuns=0 active_tuns=0 id rest cur_cc cur_qd
    while IFS='|' read -r id rest; do
        [[ -z "$id" ]] && continue
        total_tuns=$((total_tuns + 1))
        ip link show "neco-${id}" >/dev/null 2>&1 && active_tuns=$((active_tuns + 1))
    done < "$CONFIG_FILE"

    cur_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
    cur_qd=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "unknown")

    echo -e "${CYAN}${BOLD}"
    echo "  ╭────────────────────────────────────────────────"
    echo "  │  ⚡ NECO GRE TUNNEL MANAGER"
    echo "  │  ${DIM}GitHub: mhdihmd-code/neco-gre${RESET}${CYAN}${BOLD}"
    echo "  ├────────────────────────────────────────────────"
    echo -e "  │  ${GREEN}● Active: ${active_tuns}/${total_tuns}${RESET}  ${DIM}|${RESET}  ${YELLOW}TCP: ${cur_cc}/${cur_qd}${RESET}  ${DIM}|${RESET}  ${BLUE}Auto-Reboot: ON${RESET}${CYAN}${BOLD}"
    echo "  ╰────────────────────────────────────────────────"
    echo -e "${RESET}"
}

section_header() {
    local title="$1"
    local fa_sub="$2"
    echo ""
    echo -e "${MAGENTA}${BOLD}  ◈ ${title}${RESET}"
    [[ -n "$fa_sub" ]] && echo -e "${DIM}    ${fa_sub}${RESET}"
    echo -e "${DIM}  ────────────────────────────────────────────────${RESET}"
}

get_subnet_octet() {
    local tid="$1"
    [[ "$tid" =~ ^[0-9]+$ ]] || tid=1
    echo $((29 + tid))
}

rebuild_nat() {
    iptables -t nat -S PREROUTING 2>/dev/null | grep "132\.168\." | sed 's/^-A /-D /' | while read -r rule; do
        iptables -t nat $rule 2>/dev/null
    done

    iptables -t nat -S POSTROUTING 2>/dev/null | grep -E "^-A POSTROUTING (-o neco-[0-9]+ )?-j MASQUERADE$" | sed 's/^-A /-D /' | while read -r rule; do
        iptables -t nat $rule 2>/dev/null
    done

    local has_iran=0 has_masq=0 has_realip=0
    local id loc ip_ir ip_fo ports ssh_port fwd_mode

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
                local PORT_ARR p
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
    local id="$1"
    local loc="$2"
    local IP_IRAN="$3"
    local IP_FOREIGN="$4"
    local fwd_mode="${5:-masquerade}"

    local TUN_NAME="neco-${id}"
    local octet=$(get_subnet_octet "$id")
    local IRAN_TUN_IP="132.168.${octet}.2"
    local FOREIGN_TUN_IP="132.168.${octet}.1"
    local TABLE_ID=$((1000 + id))

    sudo ip tunnel del "$TUN_NAME" 2>/dev/null || true
    sudo ip rule del from "$FOREIGN_TUN_IP" table "$TABLE_ID" 2>/dev/null || true
    sudo ip route flush table "$TABLE_ID" 2>/dev/null || true

    if [[ "$loc" == "1" ]]; then
        echo -e "${CYAN}  [*] Applying IRAN server config (${TUN_NAME} | ${fwd_mode})...${RESET}"
        # sudo iptables -t mangle -A POSTROUTING -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1380
        # sudo ip link set dev eth0 mtu 1476
        sudo ip tunnel add "$TUN_NAME" mode gre local "$IP_IRAN" remote "$IP_FOREIGN" ttl 255
        sudo ip link set "$TUN_NAME" up
        sudo ip addr add "${IRAN_TUN_IP}/30" dev "$TUN_NAME"
        sysctl net.ipv4.ip_forward=1 >/dev/null
    elif [[ "$loc" == "2" ]]; then
        echo -e "${CYAN}  [*] Applying FOREIGN server config (${TUN_NAME} | ${fwd_mode})...${RESET}"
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
    local id loc ip_ir ip_fo ports ssh_port fwd_mode
    while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode; do
        [[ -z "$id" ]] && continue
        fwd_mode=${fwd_mode:-masquerade}
        apply_single_tunnel "$id" "$loc" "$ip_ir" "$ip_fo" "$fwd_mode"
    done < "$CONFIG_FILE"
    rebuild_nat
    echo -e "${GREEN}  ✓ All tunnels applied successfully.${RESET}"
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

show_tuning_status() {
    local cc qd rmax wmax trmem twmem tfo mtup avail
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "-")
    qd=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "-")
    rmax=$(sysctl -n net.core.rmem_max 2>/dev/null || echo "-")
    wmax=$(sysctl -n net.core.wmem_max 2>/dev/null || echo "-")
    trmem=$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null | tr '\t' ' ' || echo "-")
    twmem=$(sysctl -n net.ipv4.tcp_wmem 2>/dev/null | tr '\t' ' ' || echo "-")
    tfo=$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null || echo "-")
    mtup=$(sysctl -n net.ipv4.tcp_mtu_probing 2>/dev/null || echo "-")
    avail=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || echo "-")

    echo -e "  ${CYAN}╭─${RESET} ${BOLD}Current Kernel Network Settings${RESET}"
    echo -e "  ${CYAN}│${RESET}  ${BOLD}Congestion Ctrl :${RESET} ${GREEN}${cc}${RESET} ${DIM}(available: ${avail})${RESET}"
    echo -e "  ${CYAN}│${RESET}  ${BOLD}Default Qdisc   :${RESET} ${GREEN}${qd}${RESET}"
    echo -e "  ${CYAN}│${RESET}  ${BOLD}rmem_max        :${RESET} ${YELLOW}${rmax}${RESET}"
    echo -e "  ${CYAN}│${RESET}  ${BOLD}wmem_max        :${RESET} ${YELLOW}${wmax}${RESET}"
    echo -e "  ${CYAN}│${RESET}  ${BOLD}tcp_rmem        :${RESET} ${DIM}${trmem}${RESET}"
    echo -e "  ${CYAN}│${RESET}  ${BOLD}tcp_wmem        :${RESET} ${DIM}${twmem}${RESET}"
    echo -e "  ${CYAN}│${RESET}  ${BOLD}tcp_fastopen    :${RESET} ${DIM}${tfo}${RESET}   ${DIM}|${RESET}   ${BOLD}mtu_probing:${RESET} ${DIM}${mtup}${RESET}"
    if [[ -f "$SYSCTL_FILE" ]]; then
        echo -e "  ${CYAN}│${RESET}  ${BOLD}Profile File    :${RESET} ${GREEN}ACTIVE${RESET} ${DIM}(${SYSCTL_FILE})${RESET}"
    else
        echo -e "  ${CYAN}│${RESET}  ${BOLD}Profile File    :${RESET} ${DIM}DEFAULT (not applied)${RESET}"
    fi
    echo -e "  ${CYAN}╰────────────────────────────────────────────────${RESET}"
}

network_tuning() {
    section_header "Network Tuning • BBR / FQ / Buffers" "فعال‌سازی یا بازگردانی تنظیمات بهینه‌سازی شبکه به حالت پیش‌فرض"
    show_tuning_status
    echo ""
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Enable BBR + FQ + Optimized Buffers${RESET}"
    echo -e "       ${DIM}فعال‌سازی الگوریتم BBR صف fq و افزایش بافرهای شبکه${RESET}"
    echo -e "   ${YELLOW}${BOLD}2${RESET} ▸ ${BOLD}Restore Default Settings${RESET}"
    echo -e "       ${DIM}حذف تنظیمات بهینه و بازگشت به حالت پیش‌فرض سیستم${RESET}"
    echo -e "   ${DIM}${BOLD}0${RESET} ▸ ${DIM}Back • بازگشت به منوی اصلی${RESET}"
    read -p "  Select [0-2]: " T_OPT

    case "$T_OPT" in
        1)
            modprobe tcp_bbr 2>/dev/null || true
            if ! sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw "bbr"; then
                echo -e "${RED}  ✗ Kernel does not support BBR.${RESET}"
                echo -e "${DIM}    کرنل این سرور از BBR پشتیبانی نمی‌کند${RESET}"
                return
            fi

            cat <<EOF > "$SYSCTL_FILE"
# Neco GRE Network Tuning (BBR + FQ + Buffers)
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.core.netdev_max_backlog = 250000
net.core.somaxconn = 65535
net.ipv4.tcp_rmem = 4096 87380 67108864
net.ipv4.tcp_wmem = 4096 65536 67108864
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 16384
net.ipv4.tcp_max_syn_backlog = 8192
EOF
            sysctl -p "$SYSCTL_FILE" >/dev/null 2>&1 || true
            echo ""
            echo -e "${GREEN}${BOLD}  ✓ BBR + FQ + Buffers enabled and persisted!${RESET}"
            echo -e "${DIM}    تنظیمات با موفقیت فعال شدند و پس از ریبوت باقی می‌مانند${RESET}"
            echo ""
            show_tuning_status
            ;;
        2)
            rm -f "$SYSCTL_FILE"
            sysctl -w net.core.default_qdisc=pfifo_fast >/dev/null 2>&1 || true
            sysctl -w net.ipv4.tcp_congestion_control=cubic >/dev/null 2>&1 || true
            sysctl -w net.core.rmem_default=212992 >/dev/null 2>&1 || true
            sysctl -w net.core.wmem_default=212992 >/dev/null 2>&1 || true
            sysctl -w net.core.rmem_max=212992 >/dev/null 2>&1 || true
            sysctl -w net.core.wmem_max=212992 >/dev/null 2>&1 || true
            sysctl -w net.core.netdev_max_backlog=1000 >/dev/null 2>&1 || true
            sysctl -w net.core.somaxconn=4096 >/dev/null 2>&1 || true
            sysctl -w "net.ipv4.tcp_rmem=4096 131072 6291456" >/dev/null 2>&1 || true
            sysctl -w "net.ipv4.tcp_wmem=4096 16384 4194304" >/dev/null 2>&1 || true
            sysctl -w net.ipv4.tcp_mtu_probing=0 >/dev/null 2>&1 || true
            sysctl -w net.ipv4.tcp_fastopen=1 >/dev/null 2>&1 || true
            sysctl -w net.ipv4.tcp_slow_start_after_idle=1 >/dev/null 2>&1 || true
            sysctl -w net.ipv4.tcp_notsent_lowat=4294967295 >/dev/null 2>&1 || true
            sysctl -w net.ipv4.tcp_max_syn_backlog=1024 >/dev/null 2>&1 || true
            sysctl --system >/dev/null 2>&1 || true
            echo ""
            echo -e "${GREEN}${BOLD}  ✓ Network tuning restored to kernel defaults!${RESET}"
            echo -e "${DIM}    تنظیمات بافر و BBR و fq به حالت پیش‌فرض سیستم برگشتند${RESET}"
            echo ""
            show_tuning_status
            ;;
        0|"") return ;;
        *) echo -e "${RED}  ✗ Invalid option.${RESET}" ;;
    esac
}

add_tunnel() {
    section_header "Add New Tunnel" "ساخت تانل جدید"
    if [[ -s "$CONFIG_FILE" ]]; then
        echo -ne "  ${DIM}Existing IDs: ${YELLOW}"
        awk -F'|' 'NF{printf "%s ", $1}' "$CONFIG_FILE"
        echo -e "${RESET}"
    fi

    echo -e "  ${BOLD}1) Tunnel ID [1-224]:${RESET}"
    echo -e "     ${DIM}شماره تانل را وارد کنید • باید در ایران و خارج یکسان باشد${RESET}"
    read -p "  > " TUN_ID
    if ! [[ "$TUN_ID" =~ ^[1-9][0-9]*$ ]] || (( TUN_ID > 224 )); then
        echo -e "${RED}  ✗ Invalid Tunnel ID. عدد بین 1 تا 224 وارد کنید${RESET}"
        return
    fi

    if grep -q "^${TUN_ID}|" "$CONFIG_FILE"; then
        echo -e "${RED}  ✗ Tunnel ID ${TUN_ID} already exists. این شماره قبلاً ثبت شده است${RESET}"
        return
    fi

    local octet=$(get_subnet_octet "$TUN_ID")
    echo -e "  ${GREEN}✓ Interface: neco-${TUN_ID}  |  Subnet: 132.168.${octet}.0/30${RESET}"
    echo ""

    echo -e "  ${BOLD}2) Server Location:${RESET}"
    echo -e "     ${DIM}موقعیت این سرور را مشخص کنید${RESET}"
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}IRAN${RESET}"
    echo -e "       ${DIM}سرور ایران • دریافت‌کننده ترافیک کاربران${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}FOREIGN${RESET}"
    echo -e "       ${DIM}سرور خارج • مقصد نهایی و پنل${RESET}"
    read -p "  > " LOCATION

    if [[ "$LOCATION" != "1" && "$LOCATION" != "2" ]]; then
        echo -e "${RED}  ✗ Invalid selection. عدد 1 یا 2 را وارد کنید${RESET}"
        return
    fi

    echo ""
    echo -e "  ${BOLD}3) Server Public IPs:${RESET}"
    echo -e "     ${DIM}آی‌پی عمومی هر دو سرور را وارد کنید${RESET}"
    read -p "  IRAN Server IP   : " IP_IRAN
    read -p "  FOREIGN Server IP: " IP_FOREIGN
    [[ -z "$IP_IRAN" || -z "$IP_FOREIGN" ]] && { echo -e "${RED}  ✗ IPs cannot be empty.${RESET}"; return; }

    echo ""
    echo -e "  ${BOLD}4) Forward Mode:${RESET}"
    echo -e "     ${DIM}نحوه ارسال آی‌پی کاربر به سرور خارج${RESET}"
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Masquerade${RESET}"
    echo -e "       ${DIM}حالت استاندارد و پیش‌فرض${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}Real IP${RESET}"
    echo -e "       ${DIM}نمایش آی‌پی واقعی کاربر در پنل خارج${RESET}"
    read -p "  Enter 1 or 2 [default: 1]: " MODE_OPT
    local FWD_MODE="masquerade"
    [[ "$MODE_OPT" == "2" ]] && FWD_MODE="realip"

    local PORTS="all"
    local SSH_PORT="22"

    if [[ "$LOCATION" == "1" ]]; then
        echo ""
        echo -e "  ${BOLD}5) Ports to Forward:${RESET}"
        echo -e "     ${DIM}پورت‌های فوروارد مثل 443,8443 • برای انتقال همه پورت‌ها Enter بزنید${RESET}"
        read -p "  Ports [default: all]: " INPUT_PORTS
        PORTS=${INPUT_PORTS:-all}
        PORTS=${PORTS// /}
        if [[ "$PORTS" == "all" ]]; then
            echo -e "     ${DIM}پورت اتصال SSH سرور ایران را وارد کنید تا مسدود نشود${RESET}"
            read -p "  SSH Port [default: 22]: " INPUT_SSH
            SSH_PORT=${INPUT_SSH:-22}
        fi
    fi

    echo "${TUN_ID}|${LOCATION}|${IP_IRAN}|${IP_FOREIGN}|${PORTS}|${SSH_PORT}|${FWD_MODE}" >> "$CONFIG_FILE"
    apply_single_tunnel "$TUN_ID" "$LOCATION" "$IP_IRAN" "$IP_FOREIGN" "$FWD_MODE"
    rebuild_nat
    setup_persistence
    echo ""
    echo -e "${GREEN}${BOLD}  ✓ Tunnel neco-${TUN_ID} created and active!${RESET}"
    echo -e "${DIM}    تانل با موفقیت ساخته و فعال شد${RESET}"
}

list_tunnels() {
    section_header "Configured Tunnels" "لیست تانل‌های تعریف‌شده روی این سرور"
    if [[ ! -s "$CONFIG_FILE" ]]; then
        echo -e "${YELLOW}  [!] No tunnels configured yet.${RESET}"
        echo -e "${DIM}      هنوز هیچ تانلی ساخته نشده است${RESET}"
        return 1
    fi

    local id loc ip_ir ip_fo ports ssh_port fwd_mode
    while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode; do
        [[ -z "$id" ]] && continue
        fwd_mode=${fwd_mode:-masquerade}
        local octet=$(get_subnet_octet "$id")
        local role_txt="${YELLOW}FOREIGN • خارج${RESET}"
        local local_ip="132.168.${octet}.1" peer_ip="132.168.${octet}.2"
        if [[ "$loc" == "1" ]]; then
            role_txt="${CYAN}IRAN • ایران${RESET}"
            local_ip="132.168.${octet}.2"
            peer_ip="132.168.${octet}.1"
        fi

        local state_txt="${RED}○ DOWN${RESET}"
        ip link show "neco-${id}" >/dev/null 2>&1 && state_txt="${GREEN}● UP${RESET}"

        echo -e "  ${CYAN}╭─${RESET} ${BOLD}Tunnel #${id}${RESET} ${DIM}•${RESET} ${CYAN}neco-${id}${RESET}  ${DIM}|${RESET}  ${role_txt}  ${DIM}|${RESET}  ${state_txt}"
        echo -e "  ${CYAN}│${RESET}  ${BOLD}Server IPs :${RESET} ${ip_ir} ${DIM}⇄${RESET} ${ip_fo}"
        echo -e "  ${CYAN}│${RESET}  ${BOLD}Tunnel Net :${RESET} 132.168.${octet}.0/30  ${DIM}Local .${local_ip##*.} | Peer .${peer_ip##*.}${RESET}"
        echo -e "  ${CYAN}│${RESET}  ${BOLD}Mode       :${RESET} ${YELLOW}${fwd_mode}${RESET}   ${DIM}|${RESET}   ${BOLD}Ports:${RESET} ${GREEN}${ports}${RESET}"
        echo -e "  ${CYAN}╰────────────────────────────────────────────────${RESET}"
    done < "$CONFIG_FILE"
    echo ""
    return 0
}

edit_ports() {
    list_tunnels || return
    section_header "Edit Tunnel Ports" "ویرایش پورت‌های فوروارد"
    echo -e "  ${DIM}شماره تانل مورد نظر را وارد کنید${RESET}"
    read -p "  Enter Tunnel ID: " TARGET_ID
    if ! grep -q "^${TARGET_ID}|" "$CONFIG_FILE"; then
        echo -e "${RED}  ✗ Tunnel ID $TARGET_ID not found.${RESET}"
        return
    fi

    local line=$(grep "^${TARGET_ID}|" "$CONFIG_FILE")
    local id loc ip_ir ip_fo ports ssh_port fwd_mode
    IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode <<< "$line"
    fwd_mode=${fwd_mode:-masquerade}

    if [[ "$loc" != "1" ]]; then
        echo -e "${YELLOW}  [!] Port forwarding rules are only configured on the IRAN server.${RESET}"
        echo -e "${DIM}      تنظیم پورت‌ها فقط روی سرور ایران انجام می‌شود${RESET}"
        return
    fi

    echo -e "  Current Ports for ${CYAN}neco-${id}${RESET}: ${YELLOW}${ports}${RESET}  ${DIM}SSH Port: ${ssh_port}${RESET}"
    echo ""
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Replace Ports${RESET}"
    echo -e "       ${DIM}جایگزینی کل پورت‌ها مثل 443,8443 یا 1000:2000 یا all${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}Add Port${RESET}"
    echo -e "       ${DIM}افزودن پورت جدید به لیست فعلی${RESET}"
    echo -e "   ${CYAN}${BOLD}3${RESET} ▸ ${BOLD}Remove Port${RESET}"
    echo -e "       ${DIM}حذف یک یا چند پورت از لیست فعلی${RESET}"
    echo -e "   ${CYAN}${BOLD}4${RESET} ▸ ${BOLD}Edit SSH Port${RESET}"
    echo -e "       ${DIM}تغییر پورت SSH مستثنی‌شده در حالت all${RESET}"
    read -p "  Select option [1-4]: " P_OPT

    case "$P_OPT" in
        1)
            read -p "  New ports (or 'all'): " NEW_PORTS
            NEW_PORTS=${NEW_PORTS// /}
            [[ -z "$NEW_PORTS" ]] && return
            ports="$NEW_PORTS"
            ;;
        2)
            read -p "  Port(s) to add (comma-separated): " ADD_PORTS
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
                echo -e "${YELLOW}  [!] Tunnel is currently set to 'all'. Use option 1 to set specific ports.${RESET}"
                return
            fi
            read -p "  Port(s) to remove (comma-separated): " REM_PORTS
            REM_PORTS=${REM_PORTS// /}
            local CUR_ARR REM_ARR updated=() cp rp remove
            IFS=',' read -ra CUR_ARR <<< "$ports"
            IFS=',' read -ra REM_ARR <<< "$REM_PORTS"
            for cp in "${CUR_ARR[@]}"; do
                remove=0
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
            read -p "  New SSH port [current: $ssh_port]: " NEW_SSH
            [[ -n "$NEW_SSH" ]] && ssh_port="$NEW_SSH"
            ;;
        *)
            echo -e "${RED}  ✗ Invalid option.${RESET}"
            return
            ;;
    esac

    local TMP_FILE=$(mktemp) c_id c_loc c_ir c_fo c_ports c_ssh c_mode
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
    echo -e "${GREEN}  ✓ Ports updated for neco-${TARGET_ID} -> ${ports}${RESET}"
}

edit_forward_mode() {
    list_tunnels || return
    section_header "Edit Forward Mode" "تغییر حالت ارسال آی‌پی کاربر"
    echo -e "  ${DIM}شماره تانل یا عبارت all را وارد کنید${RESET}"
    read -p "  Enter Tunnel ID or all: " TARGET_ID

    if [[ "$TARGET_ID" != "all" ]] && ! grep -q "^${TARGET_ID}|" "$CONFIG_FILE"; then
        echo -e "${RED}  ✗ Tunnel ID $TARGET_ID not found.${RESET}"
        return
    fi

    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Masquerade${RESET}"
    echo -e "       ${DIM}حالت استاندارد و پیش‌فرض${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}Real IP${RESET}"
    echo -e "       ${DIM}انتقال آی‌پی واقعی کاربر • باید در هر دو سرور تنظیم شود${RESET}"
    read -p "  Select 1 or 2: " M_OPT

    local NEW_MODE=""
    if [[ "$M_OPT" == "1" ]]; then
        NEW_MODE="masquerade"
    elif [[ "$M_OPT" == "2" ]]; then
        NEW_MODE="realip"
    else
        echo -e "${RED}  ✗ Invalid selection.${RESET}"
        return
    fi

    local TMP_FILE=$(mktemp) c_id c_loc c_ir c_fo c_ports c_ssh c_mode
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
        local id loc ip_ir ip_fo ports ssh_port fwd_mode
        IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode <<< "$line"
        apply_single_tunnel "$id" "$loc" "$ip_ir" "$ip_fo" "$fwd_mode"
        rebuild_nat
    fi

    echo -e "${GREEN}  ✓ Forward mode updated to '${NEW_MODE}'.${RESET}"
}

bulk_update() {
    list_tunnels || return
    section_header "Bulk Update IPs" "تغییر سریع آی‌پی سرور ایران یا خارج"
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Change IRAN IP${RESET}    ${DIM}• تغییر آی‌پی سرور ایران${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}Change FOREIGN IP${RESET} ${DIM}• تغییر آی‌پی سرور خارج${RESET}"
    read -p "  Select [1-2]: " B_OPT

    if [[ "$B_OPT" != "1" && "$B_OPT" != "2" ]]; then
        echo -e "${RED}  ✗ Invalid option.${RESET}"
        return
    fi

    echo -e "  ${DIM}شماره تانل یا عبارت all را وارد کنید${RESET}"
    read -p "  Enter Tunnel ID or all: " TARGET_ID
    if [[ "$TARGET_ID" != "all" ]] && ! grep -q "^${TARGET_ID}|" "$CONFIG_FILE"; then
        echo -e "${RED}  ✗ Tunnel ID $TARGET_ID not found.${RESET}"
        return
    fi

    local CURRENT_HINT=""
    if [[ "$TARGET_ID" != "all" ]]; then
        local cur_line=$(grep "^${TARGET_ID}|" "$CONFIG_FILE")
        local cur_ir cur_fo _
        IFS='|' read -r _ _ cur_ir cur_fo _ _ _ <<< "$cur_line"
        if [[ "$B_OPT" == "1" ]]; then
            CURRENT_HINT=" [current: ${cur_ir}]"
        else
            CURRENT_HINT=" [current: ${cur_fo}]"
        fi
    fi

    local NEW_IP=""
    if [[ "$B_OPT" == "1" ]]; then
        read -p "  Enter NEW IRAN IP${CURRENT_HINT}: " NEW_IP
    else
        read -p "  Enter NEW FOREIGN IP${CURRENT_HINT}: " NEW_IP
    fi

    NEW_IP=${NEW_IP// /}
    if [[ -z "$NEW_IP" ]]; then
        echo -e "${RED}  ✗ IP cannot be empty.${RESET}"
        return
    fi

    local TMP_FILE=$(mktemp) id loc ip_ir ip_fo ports ssh_port fwd_mode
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
        echo -e "${GREEN}  ✓ IRAN IP updated to ${NEW_IP} for target: ${TARGET_ID}.${RESET}"
    else
        echo -e "${GREEN}  ✓ FOREIGN IP updated to ${NEW_IP} for target: ${TARGET_ID}.${RESET}"
    fi
}

delete_tunnel() {
    list_tunnels || return
    section_header "Delete Tunnel" "حذف تانل"
    echo -e "  ${DIM}شماره تانل یا عبارت all را وارد کنید${RESET}"
    read -p "  Enter Tunnel ID or all: " DEL_ID
    if [[ "$DEL_ID" == "all" ]]; then
        local id rest
        while IFS='|' read -r id rest; do
            [[ -z "$id" ]] && continue
            local octet=$(get_subnet_octet "$id")
            local TABLE_ID=$((1000 + id))
            sudo ip tunnel del "neco-${id}" 2>/dev/null || true
            sudo ip rule del from "132.168.${octet}.1" table "$TABLE_ID" 2>/dev/null || true
            sudo ip route flush table "$TABLE_ID" 2>/dev/null || true
        done < "$CONFIG_FILE"
        > "$CONFIG_FILE"
        rebuild_nat
        echo -e "${GREEN}  ✓ All neco tunnels removed.${RESET}"
    else
        if ! grep -q "^${DEL_ID}|" "$CONFIG_FILE"; then
            echo -e "${RED}  ✗ Tunnel ID $DEL_ID not found.${RESET}"
            return
        fi
        local octet=$(get_subnet_octet "$DEL_ID")
        local TABLE_ID=$((1000 + DEL_ID))
        sudo ip tunnel del "neco-${DEL_ID}" 2>/dev/null || true
        sudo ip rule del from "132.168.${octet}.1" table "$TABLE_ID" 2>/dev/null || true
        sudo ip route flush table "$TABLE_ID" 2>/dev/null || true
        grep -v "^${DEL_ID}|" "$CONFIG_FILE" > "${CONFIG_FILE}.tmp"
        mv "${CONFIG_FILE}.tmp" "$CONFIG_FILE"
        rebuild_nat
        echo -e "${GREEN}  ✓ Tunnel neco-${DEL_ID} deleted.${RESET}"
    fi
}

if [[ "$1" == "--restore" ]]; then
    apply_all_tunnels
    exit 0
fi

setup_persistence

while true; do
    show_banner
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Add New Tunnel${RESET}"
    echo -e "       ${DIM}ساخت تانل جدید برای سرور ایران یا خارج${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}Edit Tunnel Ports${RESET}"
    echo -e "       ${DIM}مدیریت و تغییر پورت‌های فوروارد${RESET}"
    echo -e "   ${CYAN}${BOLD}3${RESET} ▸ ${BOLD}Edit Forward Mode${RESET}"
    echo -e "       ${DIM}تغییر حالت استاندارد یا ارسال آی‌پی واقعی کاربر${RESET}"
    echo -e "   ${CYAN}${BOLD}4${RESET} ▸ ${BOLD}Bulk Update IPs${RESET}"
    echo -e "       ${DIM}تغییر سریع آی‌پی سرور ایران یا خارج${RESET}"
    echo -e "   ${CYAN}${BOLD}5${RESET} ▸ ${BOLD}List Tunnels${RESET}"
    echo -e "       ${DIM}نمایش وضعیت و مشخصات کامل تانل‌ها${RESET}"
    echo -e "   ${YELLOW}${BOLD}6${RESET} ▸ ${BOLD}Network Tuning • BBR / FQ / Buffer${RESET}"
    echo -e "       ${DIM}فعال‌سازی یا بازگردانی به حالت پیش‌فرض تنظیمات شبکه${RESET}"
    echo -e "   ${RED}${BOLD}7${RESET} ▸ ${BOLD}Delete Tunnel${RESET}"
    echo -e "       ${DIM}حذف تکی یا همگانی تانل‌ها${RESET}"
    echo -e "   ${DIM}${BOLD}0${RESET} ▸ ${DIM}Exit • خروج از برنامه${RESET}"
    echo -e "${DIM}  ────────────────────────────────────────────────${RESET}"
    echo -e "  ${DIM}گزینه مورد نظر را وارد کنید${RESET}"
    read -p "  Select an option: " CHOICE

    case "$CHOICE" in
        1) add_tunnel ;;
        2) edit_ports ;;
        3) edit_forward_mode ;;
        4) bulk_update ;;
        5) list_tunnels ;;
        6) network_tuning ;;
        7) delete_tunnel ;;
        0) exit 0 ;;
        *) echo -e "${RED}  ✗ Invalid selection. عدد بین 0 تا 7 وارد کنید${RESET}" ;;
    esac
    echo ""
done
SCRIPT_EOF

chmod +x /usr/local/bin/neco-gre
echo "[+] Installation complete! Launching neco-gre..."
exec /usr/local/bin/neco-gre

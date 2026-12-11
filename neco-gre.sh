#!/bin/bash

CYAN='\033[0;36m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
RESET='\033[0m'

CONFIG_DIR="/etc/neco-gre"
CC_CONF="$CONFIG_DIR/cc.conf"
BIN_PATH="/usr/local/bin/neco-gre"
SERVICE_PATH="/etc/systemd/system/neco-gre.service"
SYSCTL_PATH="/etc/sysctl.d/99-neco-gre.conf"
DEFAULT_MTU="1440"

if [[ $EUID -ne 0 ]]; then
  echo -e "${RED}[!] Please run this script as root (use sudo).${RESET}"
  exit 1
fi

mkdir -p "$CONFIG_DIR"

get_saved_cc() {
  local CC_ALGO="bbr"
  if [[ -f "$CC_CONF" ]]; then
    # shellcheck disable=SC1090
    source "$CC_CONF"
  fi
  echo "${CC_ALGO:-bbr}"
}

self_install() {
  local current_script
  current_script=$(readlink -f "$0")
  if [[ "$current_script" != "$BIN_PATH" ]]; then
    cp "$current_script" "$BIN_PATH"
    chmod +x "$BIN_PATH"
  fi
}

setup_systemd() {
  if [[ ! -f "$SERVICE_PATH" ]]; then
    cat <<EOF > "$SERVICE_PATH"
[Unit]
Description=NECO Persistent GRE Tunnels Manager
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$BIN_PATH --restore
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable neco-gre.service >/dev/null 2>&1
  fi
}

optimize_kernel() {
  local role="$1"
  local selected_cc qdisc cc

  rm -f /etc/sysctl.d/99-z-neco-burst.conf /etc/sysctl.d/99-bbr.conf
  selected_cc=$(get_saved_cc)

  if [[ "$selected_cc" == "bbr" ]]; then
    modprobe tcp_bbr 2>/dev/null || true
    if sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw "bbr"; then
      cc="bbr"
      qdisc="fq"
    else
      cc="cubic"
      qdisc="fq_codel"
    fi
  else
    cc="cubic"
    qdisc="fq_codel"
  fi

  if [[ "$role" == "1" ]]; then
    cat <<EOF > "$SYSCTL_PATH"
# NECO Multi-GRE Clean Config (IRAN)
net.ipv4.ip_forward = 1
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 0
net.core.default_qdisc = $qdisc
net.ipv4.tcp_congestion_control = $cc
EOF
  else
    cat <<EOF > "$SYSCTL_PATH"
# NECO Multi-GRE Clean Config (FOREIGN)
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 0
net.core.default_qdisc = $qdisc
net.ipv4.tcp_congestion_control = $cc
EOF
  fi

  sysctl -p "$SYSCTL_PATH" >/dev/null 2>&1 || true
}

select_congestion_control() {
  local cur_cc cur_qdisc avail_cc
  modprobe tcp_bbr 2>/dev/null || true
  cur_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
  cur_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null)
  avail_cc=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null)

  echo -e "\n${CYAN}--- انتخاب الگوریتم کنترل ازدحام (BBR / CUBIC) ---${RESET}"
  echo -e "وضعیت فعلی سرور: ${GREEN}${cur_cc} + ${cur_qdisc}${RESET}"
  echo -e "الگوریتم‌های پشتیبانی‌شده در کرنل: ${YELLOW}${avail_cc}${RESET}"
  echo "-------------------------------------------------------------------"
  echo -e "${GREEN}1 - BBR + fq (پیشنهادی برای سرعت دانلود بالا و گیم)${RESET}"
  echo "    • مناسب برای سرور خارج و مسیرهای بین‌المللی دارای پکت‌لاس یا پینگ بالا."
  echo "    • در زمان افت لحظه‌ای شبکه، سرعت دانلود را ناگهان نصف نمی‌کند و جیتر کمتری دارد."
  echo ""
  echo -e "${YELLOW}2 - CUBIC + fq_codel (استاندارد لینوکس / سرورهای مجازی محدود)${RESET}"
  echo "    • مناسب برای سرورهایی که هسته آن‌ها از BBR پشتیبانی نمی‌کند (مثل OpenVZ/LXC)."
  echo "    • اگر روی یک سرور خاص با BBR نوسان آپلود یا ناپایداری داشتید، این گزینه پایدارتر است."
  echo "-------------------------------------------------------------------"
  read -r -p "یک گزینه را انتخاب کنید (1 یا 2): " CC_CHOICE

  local new_cc=""
  if [[ "$CC_CHOICE" == "1" ]]; then
    if ! echo "$avail_cc" | grep -qw "bbr"; then
      echo -e "${RED}[!] هسته این سرور از BBR پشتیبانی نمی‌کند (احتمالاً مجازی‌سازی OpenVZ/LXC است).${RESET}"
      echo -e "${YELLOW}[*] گزینه 2 (CUBIC) برای این سرور قابل استفاده است.${RESET}"
      return
    fi
    new_cc="bbr"
  elif [[ "$CC_CHOICE" == "2" ]]; then
    new_cc="cubic"
  else
    echo -e "${RED}[!] انتخاب نامعتبر است.${RESET}"
    return
  fi

  echo "CC_ALGO=\"$new_cc\"" > "$CC_CONF"

  # Detect server role from existing tunnels (default to role 2 if none exist yet)
  local detected_role="2"
  shopt -s nullglob
  for conf in "$CONFIG_DIR"/tun_*.conf; do
    local LOCATION=""
    # shellcheck disable=SC1090
    source "$conf"
    if [[ "$LOCATION" == "1" ]]; then
      detected_role="1"
      break
    fi
  done
  shopt -u nullglob

  optimize_kernel "$detected_role"
  echo -e "${GREEN}[+] الگوریتم شبکه با موفقیت روی $(sysctl -n net.ipv4.tcp_congestion_control) + $(sysctl -n net.core.default_qdisc) تنظیم و دائمی شد.${RESET}"
}

remove_tunnel_runtime() {
  local conf="$1"
  local TUN_ID="" TUN_NAME="" LOCATION="" IP_IRAN="" IP_FOREIGN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" PORTS="" MTU=""
  # shellcheck disable=SC1090
  source "$conf"
  MTU="${MTU:-$DEFAULT_MTU}"
  local mss=$((MTU - 80))

  if [[ "$LOCATION" == "1" ]]; then
    while iptables -w -t nat -D PREROUTING -p tcp -m multiport --dports "$PORTS" -m comment --comment "$TUN_NAME" -j DNAT --to-destination "$IP_LOCAL_FOREIGN" 2>/dev/null; do :; done
    while iptables -w -t nat -D PREROUTING -p udp -m multiport --dports "$PORTS" -m comment --comment "$TUN_NAME" -j DNAT --to-destination "$IP_LOCAL_FOREIGN" 2>/dev/null; do :; done

    while iptables -w -t nat -D POSTROUTING -o "$TUN_NAME" -j SNAT --to-source "$IP_LOCAL_IRAN" 2>/dev/null; do :; done
    while iptables -w -t nat -D POSTROUTING -o "$TUN_NAME" -j MASQUERADE 2>/dev/null; do :; done

    while iptables -w -D FORWARD -i "$TUN_NAME" -j ACCEPT 2>/dev/null; do :; done
    while iptables -w -D FORWARD -o "$TUN_NAME" -j ACCEPT 2>/dev/null; do :; done

    while iptables -w -t mangle -D FORWARD -o "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss" 2>/dev/null; do :; done
    while iptables -w -t mangle -D FORWARD -i "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss" 2>/dev/null; do :; done
    while iptables -w -t mangle -D FORWARD -o "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360 2>/dev/null; do :; done
    while iptables -w -t mangle -D FORWARD -i "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360 2>/dev/null; do :; done
    while iptables -w -t mangle -D FORWARD -o "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done
    while iptables -w -t mangle -D FORWARD -i "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done
  fi

  tc qdisc del dev "$TUN_NAME" root 2>/dev/null || true
  ip link set "$TUN_NAME" down 2>/dev/null || true
  ip tunnel del "$TUN_NAME" 2>/dev/null || true
}

apply_tunnel() {
  local conf="$1"
  local TUN_ID="" TUN_NAME="" LOCATION="" IP_IRAN="" IP_FOREIGN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" PORTS="" MTU=""
  # shellcheck disable=SC1090
  source "$conf"
  MTU="${MTU:-$DEFAULT_MTU}"
  local mss=$((MTU - 80))

  modprobe ip_gre 2>/dev/null || true
  remove_tunnel_runtime "$conf"

  iptables -w -C INPUT -p gre -j ACCEPT 2>/dev/null || iptables -w -I INPUT -p gre -j ACCEPT

  if [[ "$LOCATION" == "1" ]]; then
    ip tunnel add "$TUN_NAME" mode gre local "$IP_IRAN" remote "$IP_FOREIGN" ttl 255 key "$TUN_ID" || return 1
    ip link set "$TUN_NAME" mtu "$MTU" up
    ip addr add "${IP_LOCAL_IRAN}/30" dev "$TUN_NAME"

    optimize_kernel "1"
    sysctl -w "net.ipv4.conf.${TUN_NAME}.rp_filter=0" >/dev/null 2>&1 || true

    iptables -w -C FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || \
      iptables -w -I FORWARD 1 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

    iptables -w -C FORWARD -i "$TUN_NAME" -j ACCEPT 2>/dev/null || iptables -w -A FORWARD -i "$TUN_NAME" -j ACCEPT
    iptables -w -C FORWARD -o "$TUN_NAME" -j ACCEPT 2>/dev/null || iptables -w -A FORWARD -o "$TUN_NAME" -j ACCEPT

    iptables -w -t mangle -C FORWARD -o "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss" 2>/dev/null || \
      iptables -w -t mangle -A FORWARD -o "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss"
    iptables -w -t mangle -C FORWARD -i "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss" 2>/dev/null || \
      iptables -w -t mangle -A FORWARD -i "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss"

    iptables -w -t nat -C PREROUTING -p tcp -m multiport --dports "$PORTS" -m comment --comment "$TUN_NAME" -j DNAT --to-destination "$IP_LOCAL_FOREIGN" 2>/dev/null || \
      iptables -w -t nat -I PREROUTING 1 -p tcp -m multiport --dports "$PORTS" -m comment --comment "$TUN_NAME" -j DNAT --to-destination "$IP_LOCAL_FOREIGN"

    iptables -w -t nat -C PREROUTING -p udp -m multiport --dports "$PORTS" -m comment --comment "$TUN_NAME" -j DNAT --to-destination "$IP_LOCAL_FOREIGN" 2>/dev/null || \
      iptables -w -t nat -I PREROUTING 1 -p udp -m multiport --dports "$PORTS" -m comment --comment "$TUN_NAME" -j DNAT --to-destination "$IP_LOCAL_FOREIGN"

    iptables -w -t nat -C POSTROUTING -o "$TUN_NAME" -j SNAT --to-source "$IP_LOCAL_IRAN" 2>/dev/null || \
      iptables -w -t nat -A POSTROUTING -o "$TUN_NAME" -j SNAT --to-source "$IP_LOCAL_IRAN"

  elif [[ "$LOCATION" == "2" ]]; then
    ip tunnel add "$TUN_NAME" mode gre local "$IP_FOREIGN" remote "$IP_IRAN" ttl 255 key "$TUN_ID" || return 1
    ip link set "$TUN_NAME" mtu "$MTU" up
    ip addr add "${IP_LOCAL_FOREIGN}/30" dev "$TUN_NAME"

    optimize_kernel "2"
    sysctl -w "net.ipv4.conf.${TUN_NAME}.rp_filter=0" >/dev/null 2>&1 || true

    iptables -w -C INPUT ! -i NECO+ -p icmp -j DROP 2>/dev/null || \
      iptables -w -A INPUT ! -i NECO+ -p icmp -j DROP
  fi

  return 0
}

restore_all() {
  shopt -s nullglob
  local files=("$CONFIG_DIR"/tun_*.conf)
  shopt -u nullglob

  if [[ ${#files[@]} -eq 0 ]]; then
    optimize_kernel "2"
    return
  fi

  for conf in "${files[@]}"; do
    apply_tunnel "$conf"
  done
}

add_tunnel() {
  echo -e "\n${CYAN}--- Add New NECO Tunnel ---${RESET}"
  echo "Select server location:"
  echo "1 - IRAN"
  echo "2 - FOREIGN"
  read -r -p "Enter 1 or 2: " LOCATION

  if [[ "$LOCATION" != "1" && "$LOCATION" != "2" ]]; then
    echo -e "${RED}[!] Invalid selection.${RESET}"
    return
  fi

  read -r -p "Enter Tunnel ID (1-250, same on both servers): " TUN_ID
  if ! [[ "$TUN_ID" =~ ^[0-9]+$ ]] || (( TUN_ID < 1 || TUN_ID > 250 )); then
    echo -e "${RED}[!] Tunnel ID must be a number between 1 and 250.${RESET}"
    return
  fi

  local conf="$CONFIG_DIR/tun_${TUN_ID}.conf"
  if [[ -f "$conf" ]]; then
    echo -e "${RED}[!] Tunnel NECO-${TUN_ID} already exists. Delete it first or pick another ID.${RESET}"
    return
  fi

  read -r -p "Enter IRAN server IP: " IP_IRAN
  read -r -p "Enter FOREIGN server IP: " IP_FOREIGN

  if [[ -z "$IP_IRAN" || -z "$IP_FOREIGN" ]]; then
    echo -e "${RED}[!] IPs cannot be empty.${RESET}"
    return
  fi

  read -r -p "Enter MTU (1280-1472, press Enter for default ${DEFAULT_MTU}): " MTU
  MTU="${MTU:-$DEFAULT_MTU}"
  if ! [[ "$MTU" =~ ^[0-9]+$ ]] || (( MTU < 1280 || MTU > 1472 )); then
    echo -e "${RED}[!] MTU must be between 1280 and 1472.${RESET}"
    return
  fi

  local PORTS=""
  if [[ "$LOCATION" == "1" ]]; then
    read -r -p "Enter ports to forward (e.g. 443 or 443,8443 or 2000:3000): " PORTS
    PORTS="${PORTS// /}"
    PORTS="${PORTS//-/:}"
    if [[ -z "$PORTS" ]]; then
      echo -e "${RED}[!] Ports cannot be empty for IRAN server.${RESET}"
      return
    fi
  fi

  local TUN_NAME="NECO-${TUN_ID}"
  local IP_LOCAL_FOREIGN="10.10.${TUN_ID}.1"
  local IP_LOCAL_IRAN="10.10.${TUN_ID}.2"

  cat <<EOF > "$conf"
TUN_ID="$TUN_ID"
TUN_NAME="$TUN_NAME"
LOCATION="$LOCATION"
IP_IRAN="$IP_IRAN"
IP_FOREIGN="$IP_FOREIGN"
IP_LOCAL_IRAN="$IP_LOCAL_IRAN"
IP_LOCAL_FOREIGN="$IP_LOCAL_FOREIGN"
PORTS="$PORTS"
MTU="$MTU"
EOF

  if apply_tunnel "$conf"; then
    setup_systemd
    echo -e "${GREEN}[+] Tunnel $TUN_NAME created & saved permanently!${RESET}"
    if [[ "$LOCATION" == "1" ]]; then
      echo -e "${YELLOW}    Local: $IP_LOCAL_IRAN  <->  Remote: $IP_LOCAL_FOREIGN | MTU: $MTU | Ports: $PORTS${RESET}"
    else
      echo -e "${YELLOW}    Local: $IP_LOCAL_FOREIGN  <->  Remote: $IP_LOCAL_IRAN | MTU: $MTU${RESET}"
    fi
  else
    rm -f "$conf"
    echo -e "${RED}[!] Failed to create tunnel $TUN_NAME. Check your local/remote IPs.${RESET}"
  fi
}

list_tunnels() {
  echo -e "\n${CYAN}--- Saved NECO Tunnels ---${RESET}"
  shopt -s nullglob
  local files=("$CONFIG_DIR"/tun_*.conf)
  shopt -u nullglob

  if [[ ${#files[@]} -eq 0 ]]; then
    echo -e "${YELLOW}No tunnels configured yet.${RESET}"
    return 1
  fi

  printf "%-4s %-10s %-8s %-16s %-14s %-6s %-16s %-8s\n" "ID" "NAME" "ROLE" "PEER IP" "LOCAL TUN" "MTU" "PORTS" "STATUS"
  echo "--------------------------------------------------------------------------------------------"

  for conf in "${files[@]}"; do
    local TUN_ID="" TUN_NAME="" LOCATION="" IP_IRAN="" IP_FOREIGN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" PORTS="" MTU=""
    # shellcheck disable=SC1090
    source "$conf"
    MTU="${MTU:-$DEFAULT_MTU}"

    local role peer_ip local_tun ports_disp status
    if [[ "$LOCATION" == "1" ]]; then
      role="IRAN"
      peer_ip="$IP_FOREIGN"
      local_tun="$IP_LOCAL_IRAN"
      ports_disp="$PORTS"
    else
      role="FOREIGN"
      peer_ip="$IP_IRAN"
      local_tun="$IP_LOCAL_FOREIGN"
      ports_disp="-"
    fi

    if ip link show "$TUN_NAME" >/dev/null 2>&1; then
      status="${GREEN}UP${RESET}"
    else
      status="${RED}DOWN${RESET}"
    fi

    printf "%-4s %-10s %-8s %-16s %-14s %-6s %-16s %b\n" "$TUN_ID" "$TUN_NAME" "$role" "$peer_ip" "$local_tun" "$MTU" "$ports_disp" "$status"
  done
  return 0
}

edit_ports() {
  list_tunnels || return
  echo ""
  read -r -p "Enter Tunnel ID to edit ports: " TUN_ID
  local conf="$CONFIG_DIR/tun_${TUN_ID}.conf"

  if [[ ! -f "$conf" ]]; then
    echo -e "${RED}[!] Tunnel ID $TUN_ID not found.${RESET}"
    return
  fi

  local LOCATION="" PORTS="" TUN_NAME=""
  # shellcheck disable=SC1090
  source "$conf"

  if [[ "$LOCATION" != "1" ]]; then
    echo -e "${YELLOW}[!] Port forwarding only applies to IRAN tunnels.${RESET}"
    return
  fi

  echo -e "Current ports for ${CYAN}$TUN_NAME${RESET}: ${YELLOW}$PORTS${RESET}"
  read -r -p "Enter NEW full port list (e.g. 443,8443,2000:3000): " NEW_PORTS
  NEW_PORTS="${NEW_PORTS// /}"
  NEW_PORTS="${NEW_PORTS//-/:}"

  if [[ -z "$NEW_PORTS" ]]; then
    echo -e "${RED}[!] Ports cannot be empty.${RESET}"
    return
  fi

  remove_tunnel_runtime "$conf"
  sed -i "s|^PORTS=.*|PORTS=\"$NEW_PORTS\"|" "$conf"

  if apply_tunnel "$conf"; then
    echo -e "${GREEN}[+] Ports updated for $TUN_NAME -> $NEW_PORTS${RESET}"
  else
    echo -e "${RED}[!] Failed to reapply tunnel $TUN_NAME.${RESET}"
  fi
}

delete_tunnel() {
  list_tunnels || return
  echo ""
  read -r -p "Enter Tunnel ID to delete: " TUN_ID
  local conf="$CONFIG_DIR/tun_${TUN_ID}.conf"

  if [[ ! -f "$conf" ]]; then
    echo -e "${RED}[!] Tunnel ID $TUN_ID not found.${RESET}"
    return
  fi

  remove_tunnel_runtime "$conf"
  rm -f "$conf"
  echo -e "${GREEN}[+] Tunnel NECO-${TUN_ID} and its iptables rules were removed permanently.${RESET}"
}

test_tunnel() {
  list_tunnels || return
  echo ""
  read -r -p "Enter Tunnel ID to test: " TUN_ID
  local conf="$CONFIG_DIR/tun_${TUN_ID}.conf"

  if [[ ! -f "$conf" ]]; then
    echo -e "${RED}[!] Tunnel ID $TUN_ID not found.${RESET}"
    return
  fi

  local LOCATION="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" TUN_NAME=""
  # shellcheck disable=SC1090
  source "$conf"

  local target_ip
  if [[ "$LOCATION" == "1" ]]; then
    target_ip="$IP_LOCAL_FOREIGN"
  else
    target_ip="$IP_LOCAL_IRAN"
  fi

  echo -e "${YELLOW}[*] Pinging peer internal IP ($target_ip) via $TUN_NAME...${RESET}"
  if ping -c 3 -W 2 "$target_ip"; then
    echo -e "${GREEN}[+] Tunnel $TUN_NAME is reachable!${RESET}"
  else
    echo -e "${RED}[!] Ping failed. Check that NECO-${TUN_ID} is also set up on the peer server and GRE is not blocked.${RESET}"
  fi
}

check_status() {
  echo -e "\n${CYAN}--- Kernel & Tunnel Status ---${RESET}"
  echo -e "IP Forwarding:      ${GREEN}$(sysctl -n net.ipv4.ip_forward 2>/dev/null)${RESET}"
  echo -e "TCP Congestion:     ${GREEN}$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)${RESET}"
  echo -e "Default Qdisc:      ${GREEN}$(sysctl -n net.core.default_qdisc 2>/dev/null)${RESET}"
  echo -e "TCP Write Buffer:   ${GREEN}$(sysctl -n net.ipv4.tcp_wmem 2>/dev/null)${RESET}"
  echo -e "TCP Read Buffer:    ${GREEN}$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null)${RESET}"
  echo ""
  echo -e "${CYAN}Active NECO Interfaces:${RESET}"
  shopt -s nullglob
  local found=0
  for conf in "$CONFIG_DIR"/tun_*.conf; do
    local TUN_NAME=""
    # shellcheck disable=SC1090
    source "$conf"
    if ip link show "$TUN_NAME" >/dev/null 2>&1; then
      found=1
      local cur_mtu
      cur_mtu=$(ip -o link show "$TUN_NAME" | awk '{for(i=1;i<=NF;i++) if($i=="mtu") print $(i+1)}')
      echo -e "  ${YELLOW}${TUN_NAME}${RESET} -> MTU: ${GREEN}${cur_mtu}${RESET}"
    fi
  done
  shopt -u nullglob
  if [[ "$found" -eq 0 ]]; then
    echo -e "  ${YELLOW}No active NECO interfaces found.${RESET}"
  fi
}

if [[ "$1" == "--restore" ]]; then
  restore_all
  exit 0
fi

self_install
setup_systemd

while true; do
  ACTIVE_CC=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null | tr '[:lower:]' '[:upper:]')
  echo -e "${CYAN}"
  echo "========================================="
  echo "        NECO Multi-GRE Manager"
  echo "========================================="
  echo -e "${RESET}"
  echo "1 - Add New Tunnel (Auto-Persistent)"
  echo "2 - List Tunnels & Status"
  echo "3 - Edit Tunnel Ports (IRAN)"
  echo "4 - Test Tunnel Connection"
  echo "5 - Restart / Reapply All Tunnels"
  echo "6 - Delete a Tunnel"
  echo "7 - Check Kernel & Tunnel Status"
  echo -e "8 - Switch BBR / CUBIC ${YELLOW}[Active: ${ACTIVE_CC}]${RESET}"
  echo "0 - Exit"
  echo ""
  read -r -p "Select an option: " CHOICE

  case "$CHOICE" in
    1) add_tunnel ;;
    2) list_tunnels ;;
    3) edit_ports ;;
    4) test_tunnel ;;
    5) restore_all && echo -e "${GREEN}[+] All saved tunnels reapplied.${RESET}" ;;
    6) delete_tunnel ;;
    7) check_status ;;
    8) select_congestion_control ;;
    0) exit 0 ;;
    *) echo -e "${RED}[!] Invalid option.${RESET}" ;;
  esac
  echo ""
  read -r -p "Press Enter to continue..." _
done

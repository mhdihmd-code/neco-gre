#!/bin/bash

CYAN='\033[0;36m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
RESET='\033[0m'

CONFIG_DIR="/etc/neco-gre"
BIN_PATH="/usr/local/bin/neco-gre"
SERVICE_PATH="/etc/systemd/system/neco-gre.service"

if [[ $EUID -ne 0 ]]; then
  echo -e "${RED}[!] Please run this script as root (use sudo).${RESET}"
  exit 1
fi

mkdir -p "$CONFIG_DIR"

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

enable_forwarding() {
  sysctl -w net.ipv4.ip_forward=1 >/dev/null
  echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-neco-gre.conf
}

remove_tunnel_runtime() {
  local conf="$1"
  local TUN_ID="" TUN_NAME="" LOCATION="" IP_IRAN="" IP_FOREIGN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" PORTS=""
  # shellcheck disable=SC1090
  source "$conf"

  if [[ "$LOCATION" == "1" ]]; then
    while iptables -w -t nat -D PREROUTING -p tcp -m multiport --dports "$PORTS" -m comment --comment "$TUN_NAME" -j DNAT --to-destination "$IP_LOCAL_FOREIGN" 2>/dev/null; do :; done
    while iptables -w -t nat -D PREROUTING -p udp -m multiport --dports "$PORTS" -m comment --comment "$TUN_NAME" -j DNAT --to-destination "$IP_LOCAL_FOREIGN" 2>/dev/null; do :; done
    while iptables -w -t nat -D POSTROUTING -o "$TUN_NAME" -j MASQUERADE 2>/dev/null; do :; done
    while iptables -w -D FORWARD -i "$TUN_NAME" -j ACCEPT 2>/dev/null; do :; done
    while iptables -w -D FORWARD -o "$TUN_NAME" -j ACCEPT 2>/dev/null; do :; done
    while iptables -w -t mangle -D FORWARD -o "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360 2>/dev/null; do :; done
    while iptables -w -t mangle -D FORWARD -i "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360 2>/dev/null; do :; done
  fi

  ip link set "$TUN_NAME" down 2>/dev/null || true
  ip tunnel del "$TUN_NAME" 2>/dev/null || true
}

apply_tunnel() {
  local conf="$1"
  local TUN_ID="" TUN_NAME="" LOCATION="" IP_IRAN="" IP_FOREIGN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" PORTS=""
  # shellcheck disable=SC1090
  source "$conf"

  modprobe ip_gre 2>/dev/null || true

  ip link set "$TUN_NAME" down 2>/dev/null || true
  ip tunnel del "$TUN_NAME" 2>/dev/null || true

  iptables -w -C INPUT -p gre -j ACCEPT 2>/dev/null || iptables -w -I INPUT -p gre -j ACCEPT

  if [[ "$LOCATION" == "1" ]]; then
    ip tunnel add "$TUN_NAME" mode gre local "$IP_IRAN" remote "$IP_FOREIGN" ttl 255 key "$TUN_ID" || return 1
    ip link set "$TUN_NAME" up
    ip addr add "${IP_LOCAL_IRAN}/30" dev "$TUN_NAME"

    enable_forwarding

    iptables -w -C FORWARD -i "$TUN_NAME" -j ACCEPT 2>/dev/null || iptables -w -I FORWARD -i "$TUN_NAME" -j ACCEPT
    iptables -w -C FORWARD -o "$TUN_NAME" -j ACCEPT 2>/dev/null || iptables -w -I FORWARD -o "$TUN_NAME" -j ACCEPT

    iptables -w -t mangle -C FORWARD -o "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360 2>/dev/null || \
      iptables -w -t mangle -A FORWARD -o "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360
    iptables -w -t mangle -C FORWARD -i "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360 2>/dev/null || \
      iptables -w -t mangle -A FORWARD -i "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360

    iptables -w -t nat -C PREROUTING -p tcp -m multiport --dports "$PORTS" -m comment --comment "$TUN_NAME" -j DNAT --to-destination "$IP_LOCAL_FOREIGN" 2>/dev/null || \
      iptables -w -t nat -I PREROUTING 1 -p tcp -m multiport --dports "$PORTS" -m comment --comment "$TUN_NAME" -j DNAT --to-destination "$IP_LOCAL_FOREIGN"

    iptables -w -t nat -C PREROUTING -p udp -m multiport --dports "$PORTS" -m comment --comment "$TUN_NAME" -j DNAT --to-destination "$IP_LOCAL_FOREIGN" 2>/dev/null || \
      iptables -w -t nat -I PREROUTING 1 -p udp -m multiport --dports "$PORTS" -m comment --comment "$TUN_NAME" -j DNAT --to-destination "$IP_LOCAL_FOREIGN"

    iptables -w -t nat -C POSTROUTING -o "$TUN_NAME" -j MASQUERADE 2>/dev/null || \
      iptables -w -t nat -A POSTROUTING -o "$TUN_NAME" -j MASQUERADE

  elif [[ "$LOCATION" == "2" ]]; then
    ip tunnel add "$TUN_NAME" mode gre local "$IP_FOREIGN" remote "$IP_IRAN" ttl 255 key "$TUN_ID" || return 1
    ip link set "$TUN_NAME" up
    ip addr add "${IP_LOCAL_FOREIGN}/30" dev "$TUN_NAME"

    # Drop public ICMP while allowing internal ping inside NECO tunnels
    iptables -w -C INPUT ! -i NECO+ -p icmp -j DROP 2>/dev/null || \
      iptables -w -A INPUT ! -i NECO+ -p icmp -j DROP
  fi

  return 0
}

restore_all() {
  shopt -s nullglob
  for conf in "$CONFIG_DIR"/tun_*.conf; do
    apply_tunnel "$conf"
  done
  shopt -u nullglob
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
EOF

  if apply_tunnel "$conf"; then
    setup_systemd
    echo -e "${GREEN}[+] Tunnel $TUN_NAME created & saved permanently!${RESET}"
    if [[ "$LOCATION" == "1" ]]; then
      echo -e "${YELLOW}    Local: $IP_LOCAL_IRAN  <->  Remote: $IP_LOCAL_FOREIGN | Ports: $PORTS${RESET}"
    else
      echo -e "${YELLOW}    Local: $IP_LOCAL_FOREIGN  <->  Remote: $IP_LOCAL_IRAN${RESET}"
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

  printf "%-4s %-10s %-8s %-16s %-14s %-18s %-8s\n" "ID" "NAME" "ROLE" "PEER IP" "LOCAL TUN" "PORTS" "STATUS"
  echo "--------------------------------------------------------------------------------------"

  for conf in "${files[@]}"; do
    local TUN_ID="" TUN_NAME="" LOCATION="" IP_IRAN="" IP_FOREIGN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" PORTS=""
    # shellcheck disable=SC1090
    source "$conf"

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

    printf "%-4s %-10s %-8s %-16s %-14s %-18s %b\n" "$TUN_ID" "$TUN_NAME" "$role" "$peer_ip" "$local_tun" "$ports_disp" "$status"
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

# Handle systemd boot restore mode
if [[ "$1" == "--restore" ]]; then
  restore_all
  exit 0
fi

self_install
setup_systemd

while true; do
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
    0) exit 0 ;;
    *) echo -e "${RED}[!] Invalid option.${RESET}" ;;
  esac
  echo ""
  read -r -p "Press Enter to continue..." _
done

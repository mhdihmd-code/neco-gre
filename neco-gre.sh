#!/bin/bash

CYAN=$(tput setaf 6 2>/dev/null || echo '\033[0;36m')
GREEN=$(tput setaf 2 2>/dev/null || echo '\033[0;32m')
YELLOW=$(tput setaf 3 2>/dev/null || echo '\033[1;33m')
RED=$(tput setaf 1 2>/dev/null || echo '\033[0;31m')
RESET=$(tput sgr0 2>/dev/null || echo '\033[0m')

CONF_FILE="/etc/neco-gre.conf"
BIN_PATH="/usr/local/bin/neco-gre"
SERVICE_PATH="/etc/systemd/system/neco-gre.service"
LANES=4

if [[ $EUID -ne 0 ]]; then
  echo -e "${RED}[!] Please run as root (sudo).${RESET}"
  exit 1
fi

cleanup_all() {
  for i in 1 2 3 4; do
    local mark=$((100 + i))
    ip link set "neco-gre${i}" down 2>/dev/null || true
    ip tunnel del "neco-gre${i}" 2>/dev/null || true
    while ip rule del fwmark "$mark" table "$mark" 2>/dev/null; do :; done
    ip route flush table "$mark" 2>/dev/null || true
    while iptables -t mangle -D PREROUTING -i "neco-gre${i}" -j CONNMARK --set-mark "$mark" 2>/dev/null; do :; done
  done

  ip route del 10.10.10.1/32 2>/dev/null || true
  ip route del 10.10.10.2/32 2>/dev/null || true
  ip addr del 10.10.10.1/32 dev lo 2>/dev/null || true
  ip addr del 10.10.10.2/32 dev lo 2>/dev/null || true

  iptables-save -t nat 2>/dev/null | grep 'NECO-GRE' | sed 's/^-A /-D /' | while read -r rule; do
    # shellcheck disable=SC2086
    eval "iptables -t nat $rule" 2>/dev/null || true
  done

  iptables-save -t mangle 2>/dev/null | grep 'NECO-ECMP' | sed 's/^-A /-D /' | while read -r rule; do
    # shellcheck disable=SC2086
    eval "iptables -t mangle $rule" 2>/dev/null || true
  done
  iptables -t mangle -F NECO-ECMP 2>/dev/null || true
  iptables -t mangle -X NECO-ECMP 2>/dev/null || true

  while iptables -t mangle -D PREROUTING ! -i neco-gre+ -m connmark ! --mark 0 -j CONNMARK --restore-mark 2>/dev/null; do :; done
  while iptables -t mangle -D OUTPUT -m connmark ! --mark 0 -j CONNMARK --restore-mark 2>/dev/null; do :; done
  while iptables -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done
  while iptables -D INPUT ! -i neco-gre+ -p icmp -j DROP 2>/dev/null; do :; done
}

setup_iran_pinning() {
  local ports_str="$1"
  local plain_ports=()

  iptables -t mangle -A PREROUTING ! -i neco-gre+ -m connmark ! --mark 0 -j CONNMARK --restore-mark
  iptables -t mangle -N NECO-ECMP

  for i in 1 2 3; do
    local rem=$((5 - i))
    local mark=$((100 + i))
    iptables -t mangle -A NECO-ECMP -m connmark --mark 0 -m statistic --mode nth --every "$rem" --packet 0 -j CONNMARK --set-mark "$mark"
  done
  iptables -t mangle -A NECO-ECMP -m connmark --mark 0 -j CONNMARK --set-mark 104
  iptables -t mangle -A NECO-ECMP -j CONNMARK --restore-mark

  IFS=',' read -ra items <<< "$ports_str"
  for item in "${items[@]}"; do
    [[ -z "$item" ]] && continue
    if [[ "$item" == *">"* ]]; then
      local in_p="${item%%>*}"
      iptables -t mangle -A PREROUTING ! -i neco-gre+ -p tcp --dport "$in_p" -m conntrack --ctstate NEW -j NECO-ECMP
      iptables -t mangle -A PREROUTING ! -i neco-gre+ -p udp --dport "$in_p" -m conntrack --ctstate NEW -j NECO-ECMP
    else
      plain_ports+=("$item")
    fi
  done

  if [[ ${#plain_ports[@]} -gt 0 ]]; then
    local joined
    joined=$(IFS=','; echo "${plain_ports[*]}")
    iptables -t mangle -A PREROUTING ! -i neco-gre+ -p tcp -m multiport --dports "$joined" -m conntrack --ctstate NEW -j NECO-ECMP
    iptables -t mangle -A PREROUTING ! -i neco-gre+ -p udp -m multiport --dports "$joined" -m conntrack --ctstate NEW -j NECO-ECMP
  fi
}

apply_ports() {
  local ports_str="$1"
  local target_ip="$2"
  local plain_ports=()

  IFS=',' read -ra items <<< "$ports_str"
  for item in "${items[@]}"; do
    [[ -z "$item" ]] && continue
    if [[ "$item" == *">"* ]]; then
      local in_p="${item%%>*}"
      local out_p="${item##*>}"
      iptables -t nat -A PREROUTING -p tcp --dport "$in_p" -m comment --comment "NECO-GRE" -j DNAT --to-destination "${target_ip}:${out_p}"
      iptables -t nat -A PREROUTING -p udp --dport "$in_p" -m comment --comment "NECO-GRE" -j DNAT --to-destination "${target_ip}:${out_p}"
    else
      plain_ports+=("$item")
    fi
  done

  if [[ ${#plain_ports[@]} -gt 0 ]]; then
    local joined
    joined=$(IFS=','; echo "${plain_ports[*]}")
    iptables -t nat -A PREROUTING -p tcp -m multiport --dports "$joined" -m comment --comment "NECO-GRE" -j DNAT --to-destination "$target_ip"
    iptables -t nat -A PREROUTING -p udp -m multiport --dports "$joined" -m comment --comment "NECO-GRE" -j DNAT --to-destination "$target_ip"
  fi
}

apply_tunnel() {
  [[ ! -f "$CONF_FILE" ]] && exit 1
  # shellcheck disable=SC1090
  source "$CONF_FILE"
  REAL_IP="${REAL_IP:-0}"

  cleanup_all
  modprobe ip_gre 2>/dev/null || true

  sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null 2>&1
  sysctl -w net.ipv4.conf.default.rp_filter=0 >/dev/null 2>&1
  sysctl -w net.ipv4.conf.lo.rp_filter=0 >/dev/null 2>&1
  sysctl -w net.ipv4.fib_multipath_hash_policy=1 >/dev/null 2>&1

  local nexthops=()
  for i in $(seq 1 "$LANES"); do
    local local_ip remote_ip tun_ip peer_ip
    local mark=$((100 + i))
    if [[ "$LOCATION" == "1" ]]; then
      local_ip="$IP_IRAN"
      remote_ip="$IP_FOREIGN"
      tun_ip="10.10.${i}.2/30"
      peer_ip="10.10.${i}.1"
    else
      local_ip="$IP_FOREIGN"
      remote_ip="$IP_IRAN"
      tun_ip="10.10.${i}.1/30"
      peer_ip="10.10.${i}.2"
    fi

    ip tunnel add "neco-gre${i}" mode gre local "$local_ip" remote "$remote_ip" ttl 255 key "$i"
    ip link set "neco-gre${i}" up
    ip addr add "$tun_ip" dev "neco-gre${i}"
    sysctl -w "net.ipv4.conf.neco-gre${i}.rp_filter=0" >/dev/null 2>&1
    nexthops+=(nexthop via "$peer_ip" dev "neco-gre${i}" weight 1)

    if [[ "$REAL_IP" == "1" ]]; then
      ip route replace default via "$peer_ip" dev "neco-gre${i}" table "$mark"
      ip rule add fwmark "$mark" table "$mark"
    fi
  done

  if [[ "$LOCATION" == "1" ]]; then
    ip addr add 10.10.10.2/32 dev lo
    ip route replace 10.10.10.1/32 src 10.10.10.2 "${nexthops[@]}"

    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1
    iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
    apply_ports "$PORTS" "10.10.10.1"

    if [[ "$REAL_IP" == "1" ]]; then
      setup_iran_pinning "$PORTS"
    else
      iptables -t nat -A POSTROUTING -o neco-gre+ -m comment --comment "NECO-GRE" -j MASQUERADE
    fi
  else
    ip addr add 10.10.10.1/32 dev lo
    ip route replace 10.10.10.2/32 src 10.10.10.1 "${nexthops[@]}"

    if [[ "$REAL_IP" == "1" ]]; then
      for i in $(seq 1 "$LANES"); do
        iptables -t mangle -A PREROUTING -i "neco-gre${i}" -j CONNMARK --set-mark $((100 + i))
      done
      iptables -t mangle -A OUTPUT -m connmark ! --mark 0 -j CONNMARK --restore-mark
    fi

    iptables -A INPUT ! -i neco-gre+ -p icmp -j DROP
  fi
}

install_service() {
  local current_script
  current_script=$(readlink -f "$0")
  if [[ "$current_script" != "$BIN_PATH" ]]; then
    cp "$current_script" "$BIN_PATH"
    chmod +x "$BIN_PATH"
  fi

  cat <<EOF > "$SERVICE_PATH"
[Unit]
Description=NECO 4-Channel GRE Tunnel
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$BIN_PATH --apply
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable neco-gre.service >/dev/null 2>&1
}

if [[ "$1" == "--apply" ]]; then
  apply_tunnel
  exit 0
fi

echo -e "${CYAN}"
echo "===================================="
echo "      NECO 4-Channel GRE Setup"
echo "===================================="
echo -e "${RESET}"

echo "Select server location:"
echo "1 - IRAN"
echo "2 - FOREIGN"
echo "3 - Remove Tunnel"
read -r -p "Enter 1, 2 or 3: " LOCATION

if [[ "$LOCATION" == "3" ]]; then
  cleanup_all
  systemctl disable neco-gre.service >/dev/null 2>&1 || true
  rm -f "$CONF_FILE" "$SERVICE_PATH"
  systemctl daemon-reload 2>/dev/null || true
  echo -e "${GREEN}[+] All 4 GRE tunnels and rules removed.${RESET}"
  exit 0
fi

if [[ "$LOCATION" != "1" && "$LOCATION" != "2" ]]; then
  echo -e "${RED}[!] Invalid selection. Please enter 1, 2 or 3.${RESET}"
  exit 1
fi

DEFAULT_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}')

if [[ "$LOCATION" == "1" ]]; then
  read -r -p "Enter IRAN server IP [Default: ${DEFAULT_IP}]: " IP_IRAN
  IP_IRAN="${IP_IRAN:-$DEFAULT_IP}"
  read -r -p "Enter FOREIGN server IP: " IP_FOREIGN
else
  read -r -p "Enter IRAN server IP: " IP_IRAN
  read -r -p "Enter FOREIGN server IP [Default: ${DEFAULT_IP}]: " IP_FOREIGN
  IP_FOREIGN="${IP_FOREIGN:-$DEFAULT_IP}"
fi

if [[ -z "$IP_IRAN" || -z "$IP_FOREIGN" ]]; then
  echo -e "${RED}[!] Server IPs cannot be empty.${RESET}"
  exit 1
fi

PORTS=""
if [[ "$LOCATION" == "1" ]]; then
  echo -e "${YELLOW}Format: 443,8443,2000:3000 or mapped 9091>443${RESET}"
  read -r -p "Enter ports to forward: " PORTS
  PORTS="${PORTS// /}"
  PORTS="${PORTS//-/:}"
  if [[ -z "$PORTS" ]]; then
    echo -e "${RED}[!] Ports cannot be empty for IRAN server.${RESET}"
    exit 1
  fi
fi

echo ""
echo "Select Forwarding Mode (must match on BOTH servers):"
echo "1 - Standard Mode (MASQUERADE)"
echo "2 - Real-IP Mode (for 3x-ui IP Limit)"
read -r -p "Enter 1 or 2 [Default: 1]: " MODE_IN
REAL_IP="0"
[[ "$MODE_IN" == "2" ]] && REAL_IP="1"

cat <<EOF > "$CONF_FILE"
LOCATION="$LOCATION"
IP_IRAN="$IP_IRAN"
IP_FOREIGN="$IP_FOREIGN"
PORTS="$PORTS"
LANES="$LANES"
REAL_IP="$REAL_IP"
EOF

echo -e "${YELLOW}[*] Setting up 4-channel GRE tunnel...${RESET}"
apply_tunnel
install_service

MODE_TXT="Standard (MASQUERADE)"
[[ "$REAL_IP" == "1" ]] && MODE_TXT="Real-IP (3x-ui IP Limit)"
echo -e "${GREEN}[+] Done [${MODE_TXT}]! Checking 4 channels status:${RESET}"
for i in 1 2 3 4; do
  if [[ "$LOCATION" == "1" ]]; then
    TARGET="10.10.${i}.1"
  else
    TARGET="10.10.${i}.2"
  fi
  if ping -I "neco-gre${i}" -c 1 -W 1 "$TARGET" >/dev/null 2>&1; then
    echo -e "  neco-gre${i} <-> ${TARGET} : ${GREEN}UP${RESET}"
  else
    echo -e "  neco-gre${i} <-> ${TARGET} : ${YELLOW}Waiting for peer server${RESET}"
  fi
done
# END OF NECO-GRE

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
WATCHDOG_SERVICE="/etc/systemd/system/neco-watchdog.service"
WATCHDOG_LOG="/var/log/neco-watchdog.log"
SYSCTL_PATH="/etc/sysctl.d/99-neco-gre.conf"
DEFAULT_MTU="1440"

if [[ $EUID -ne 0 ]]; then
  echo -e "${RED}[!] Please run this script as root (use sudo).${RESET}"
  exit 1
fi

mkdir -p "$CONFIG_DIR"

get_saved_cc() {
  local CC_ALGO="cubic"
  if [[ -f "$CC_CONF" ]]; then
    # shellcheck disable=SC1090
    source "$CC_CONF"
  fi
  echo "${CC_ALGO:-cubic}"
}

get_primary_ip() {
  ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}'
}

get_cpu_mask() {
  local cpus
  cpus=$(nproc 2>/dev/null || echo 1)
  awk -v c="$cpus" 'BEGIN {
    full = int(c / 4); rem = c % 4; out = "";
    if (rem > 0) out = sprintf("%x", (2^rem) - 1);
    for (i = 0; i < full; i++) out = out "f";
    print (out == "" ? "1" : out);
  }'
}

human_bytes() {
  local bytes="${1:-0}"
  awk -v b="$bytes" 'BEGIN {
    if (b >= 1073741824) printf "%.1fGB", b/1073741824;
    else if (b >= 1048576) printf "%.1fMB", b/1048576;
    else if (b >= 1024) printf "%.0fKB", b/1024;
    else printf "%dB", b;
  }'
}

apply_rps() {
  local dev="$1"
  local mask
  mask=$(get_cpu_mask)
  for rxq in /sys/class/net/"$dev"/queues/rx-*; do
    if [[ -d "$rxq" ]]; then
      echo "$mask" > "$rxq/rps_cpus" 2>/dev/null || true
      echo 4096 > "$rxq/rps_flow_cnt" 2>/dev/null || true
    fi
  done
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

set_temp_cc() {
  local algo="$1"
  if [[ "$algo" == "bbr" ]]; then
    modprobe tcp_bbr 2>/dev/null || true
    if sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw "bbr"; then
      sysctl -w net.core.default_qdisc=fq net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1
      return 0
    else
      return 1
    fi
  else
    sysctl -w net.core.default_qdisc=fq_codel net.ipv4.tcp_congestion_control=cubic >/dev/null 2>&1
    return 0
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
# NECO Multi-GRE Clean Performance Config (IRAN)
net.ipv4.ip_forward = 1
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 0
net.core.default_qdisc = $qdisc
net.ipv4.tcp_congestion_control = $cc
net.core.rps_sock_flow_entries = 32768
EOF
  else
    cat <<EOF > "$SYSCTL_PATH"
# NECO Multi-GRE Clean Performance Config (FOREIGN)
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 0
net.core.default_qdisc = $qdisc
net.ipv4.tcp_congestion_control = $cc
net.core.rps_sock_flow_entries = 32768
EOF
  fi

  sysctl -p "$SYSCTL_PATH" >/dev/null 2>&1 || true

  iptables -w -t raw -C PREROUTING -p gre -j NOTRACK 2>/dev/null || \
    iptables -w -t raw -I PREROUTING 1 -p gre -j NOTRACK
  iptables -w -t raw -C OUTPUT -p gre -j NOTRACK 2>/dev/null || \
    iptables -w -t raw -I OUTPUT 1 -p gre -j NOTRACK
}

cleanup_test_tunnel() {
  ip link set NECO-TEST down 2>/dev/null || true
  ip tunnel del NECO-TEST 2>/dev/null || true
  local saved_cc
  saved_cc=$(get_saved_cc)
  set_temp_cc "$saved_cc" >/dev/null 2>&1 || true
}

run_iperf_pair() {
  local target_ip="$1"
  local port="$2"
  local dl_res ul_res
  dl_res=$(iperf3 -c "$target_ip" -p "$port" -R -P 4 -t 6 2>/dev/null | awk '/\[SUM\].*receiver/ {print $(NF-2) " " $(NF-1)}' | tail -n 1)
  ul_res=$(iperf3 -c "$target_ip" -p "$port" -P 4 -t 6 2>/dev/null | awk '/\[SUM\].*sender/ {print $(NF-2) " " $(NF-1)}' | tail -n 1)
  echo "${dl_res:-Failed}|${ul_res:-Failed}"
}

pre_tunnel_test() {
  echo -e "\n${CYAN}--- تست اتصال و سرعت قبل از ساخت تانل (Pre-Tunnel Test) ---${RESET}"
  echo "1 - تست سریع اتصال و پینگ (فقط با وارد کردن IP سرور مقابل)"
  echo "2 - تست کامل پروتکل GRE + سرعت دانلود و آپلود با انتخاب CUBIC / BBR"
  echo "0 - بازگشت به منو"
  read -r -p "یک گزینه را انتخاب کنید: " T_MODE

  if [[ "$T_MODE" == "1" ]]; then
    read -r -p "آی‌پی عمومی سرور مقابل را وارد کنید: " PEER_IP
    if [[ -z "$PEER_IP" ]]; then
      echo -e "${RED}[!] آی‌پی نمی‌تواند خالی باشد.${RESET}"
      return
    fi

    modprobe ip_gre 2>/dev/null || true
    modprobe tcp_bbr 2>/dev/null || true
    local gre_ok="NO" bbr_ok="NO"
    [[ -d /sys/module/ip_gre ]] && gre_ok="YES"
    sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw "bbr" && bbr_ok="YES"

    echo -e "\n${YELLOW}[*] بررسی آمادگی کرنل و پینگ سرور ($PEER_IP)...${RESET}"
    echo -e "ماژول GRE کرنل: ${GREEN}${gre_ok}${RESET} | پشتیبانی BBR: ${GREEN}${bbr_ok}${RESET}"
    if ping -c 5 -W 2 "$PEER_IP"; then
      echo -e "${GREEN}[+] ارتباط شبکه بین دو سرور برقرار است! می‌توانید تانل را بسازید.${RESET}"
    else
      echo -e "${RED}[!] پینگ پاسخ نداد. ممکن است ICMP روی سرور مقابل بسته باشد یا مسیر ارتباطی قطع باشد.${RESET}"
    fi

  elif [[ "$T_MODE" == "2" ]]; then
    if ! command -v iperf3 >/dev/null 2>&1; then
      echo -e "${YELLOW}[*] در حال نصب ابزار تست سرعت iperf3...${RESET}"
      if command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq && apt-get install -y -qq iperf3 >/dev/null 2>&1
      elif command -v yum >/dev/null 2>&1; then
        yum install -y -q iperf3 >/dev/null 2>&1
      fi
      if ! command -v iperf3 >/dev/null 2>&1; then
        echo -e "${RED}[!] نصب iperf3 ناموفق بود. دستی نصب کنید: apt install -y iperf3${RESET}"
        return
      fi
    fi

    echo -e "\n${CYAN}نقش این سرور را برای تست انتخاب کنید:${RESET}"
    echo "1 - سرور خارج (FOREIGN - حالت شنود / ابتدا روی خارج اجرا شود)"
    echo "2 - سرور ایران (IRAN - حالت تست‌کننده و نمایش سرعت)"
    read -r -p "انتخاب (1 یا 2): " T_ROLE

    local def_ip
    def_ip=$(get_primary_ip)

    if [[ "$T_ROLE" == "1" ]]; then
      read -r -p "آی‌پی سرور ایران (IRAN IP): " T_IRAN
      read -r -p "آی‌پی سرور خارج [پیش‌فرض: ${def_ip}]: " T_FOREIGN
      T_FOREIGN="${T_FOREIGN:-$def_ip}"
      read -r -p "پورت تست [پیش‌فرض: 5201]: " T_PORT
      T_PORT="${T_PORT:-5201}"

      if [[ -z "$T_IRAN" || -z "$T_FOREIGN" ]]; then
        echo -e "${RED}[!] آی‌پی‌ها نمی‌توانند خالی باشند.${RESET}"
        return
      fi

      echo "الگوریتم سرور خارج هنگام تست:"
      echo "1 - CUBIC + fq_codel"
      echo "2 - BBR + fq"
      echo "3 - بدون تغییر (وضعیت فعلی سرور)"
      read -r -p "انتخاب (1-3): " F_CC

      if [[ "$F_CC" == "1" ]]; then
        set_temp_cc "cubic"
      elif [[ "$F_CC" == "2" ]]; then
        set_temp_cc "bbr" || echo -e "${YELLOW}[!] این سرور از BBR پشتیبانی نمی‌کند، روی CUBIC تست می‌شود.${RESET}"
      fi

      modprobe ip_gre 2>/dev/null || true
      cleanup_test_tunnel
      iptables -w -C INPUT -p gre -j ACCEPT 2>/dev/null || iptables -w -I INPUT -p gre -j ACCEPT
      ip tunnel add NECO-TEST mode gre local "$T_FOREIGN" remote "$T_IRAN" ttl 255 key 9999
      ip link set NECO-TEST mtu 1440 up
      ip addr add 10.254.254.1/30 dev NECO-TEST
      sysctl -w net.ipv4.conf.NECO-TEST.rp_filter=0 >/dev/null 2>&1 || true

      echo -e "\n${GREEN}[+] سرور خارج آماده تست شد (Algorithm: $(sysctl -n net.ipv4.tcp_congestion_control))${RESET}"
      echo -e "${YELLOW}[*] حالا گزینه 0 -> 2 -> 2 را روی سرور ایران اجرا کنید.${RESET}"
      echo -e "${YELLOW}[*] پس از پایان تست روی ایران، اینجا کلید Ctrl+C را بزنید تا تانل موقت پاک شود.${RESET}\n"

      trap 'cleanup_test_tunnel; trap - INT; echo -e "\n${GREEN}[+] تانل موقت تست پاک شد.${RESET}"; return' INT
      iperf3 -s -p "$T_PORT"
      trap - INT
      cleanup_test_tunnel

    elif [[ "$T_ROLE" == "2" ]]; then
      read -r -p "آی‌پی سرور ایران [پیش‌فرض: ${def_ip}]: " T_IRAN
      T_IRAN="${T_IRAN:-$def_ip}"
      read -r -p "آی‌پی سرور خارج (FOREIGN IP): " T_FOREIGN
      read -r -p "پورت تست [پیش‌فرض: 5201]: " T_PORT
      T_PORT="${T_PORT:-5201}"

      if [[ -z "$T_IRAN" || -z "$T_FOREIGN" ]]; then
        echo -e "${RED}[!] آی‌پی‌ها نمی‌توانند خالی باشند.${RESET}"
        return
      fi

      echo -e "\n${CYAN}نوع تست سرعت را انتخاب کنید:${RESET}"
      echo "1 - تست با CUBIC + fq_codel"
      echo "2 - تست با BBR + fq"
      echo "3 - مقایسه هر دو (ابتدا CUBIC و سپس BBR)"
      read -r -p "انتخاب (1-3): " I_CC

      modprobe ip_gre 2>/dev/null || true
      cleanup_test_tunnel
      iptables -w -C INPUT -p gre -j ACCEPT 2>/dev/null || iptables -w -I INPUT -p gre -j ACCEPT
      ip tunnel add NECO-TEST mode gre local "$T_IRAN" remote "$T_FOREIGN" ttl 255 key 9999
      ip link set NECO-TEST mtu 1440 up
      ip addr add 10.254.254.2/30 dev NECO-TEST
      sysctl -w net.ipv4.conf.NECO-TEST.rp_filter=0 >/dev/null 2>&1 || true

      echo -e "\n${YELLOW}[1/2] بررسی اتصال پینگ داخل تانل GRE به سرور خارج...${RESET}"
      if ! ping -I NECO-TEST -c 3 -W 2 10.254.254.1 >/dev/null 2>&1; then
        echo -e "${RED}[!] پینگ داخل GRE برقرار نشد!${RESET}"
        echo -e "${YELLOW}    • مطمئن شوید گزینه 0 روی سرور خارج در حال اجراست.${RESET}"
        echo -e "${YELLOW}    • اگر روی خارج فعال است، یعنی دیتاسنتر پروتکل GRE (شماره ۴۷) را مسدود کرده است.${RESET}"
        cleanup_test_tunnel
        return
      fi

      local avg_ping
      avg_ping=$(ping -I NECO-TEST -c 4 -W 2 10.254.254.1 2>/dev/null | awk -F'/' 'END{print $5}')
      echo -e "${GREEN}[+] پروتکل GRE کاملاً باز است! میانگین پینگ داخل تانل: ${avg_ping:-N/A} ms${RESET}"

      echo -e "\n${YELLOW}[2/2] در حال اجرای تست سرعت دانلود و آپلود...${RESET}"
      local cubic_out="" bbr_out=""

      if [[ "$I_CC" == "1" || "$I_CC" == "3" ]]; then
        set_temp_cc "cubic"
        echo -e "${CYAN}[*] تست با الگوریتم CUBIC + fq_codel (حدود ۱۲ ثانیه)...${RESET}"
        cubic_out=$(run_iperf_pair "10.254.254.1" "$T_PORT")
      fi

      if [[ "$I_CC" == "2" || "$I_CC" == "3" ]]; then
        if set_temp_cc "bbr"; then
          echo -e "${CYAN}[*] تست با الگوریتم BBR + fq (حدود ۱۲ ثانیه)...${RESET}"
          bbr_out=$(run_iperf_pair "10.254.254.1" "$T_PORT")
        else
          echo -e "${RED}[!] کرنل سرور ایران از BBR پشتیبانی نمی‌کند.${RESET}"
        fi
      fi

      echo -e "\n${CYAN}================ نتیجه تست اتصال و سرعت ================${RESET}"
      echo -e "وضعیت GRE: ${GREEN}متصل (OK)${RESET} | پینگ داخلی: ${GREEN}${avg_ping:-N/A} ms${RESET}"
      if [[ -n "$cubic_out" ]]; then
        echo -e "CUBIC + fq_codel -> دانلود: ${GREEN}${cubic_out%%|*}${RESET} | آپلود: ${GREEN}${cubic_out##*|}${RESET}"
      fi
      if [[ -n "$bbr_out" ]]; then
        echo -e "BBR + fq         -> دانلود: ${GREEN}${bbr_out%%|*}${RESET} | آپلود: ${GREEN}${bbr_out##*|}${RESET}"
      fi
      echo -e "${CYAN}========================================================${RESET}"

      cleanup_test_tunnel
    else
      echo -e "${RED}[!] انتخاب نامعتبر است.${RESET}"
    fi
  fi
}

apply_port_rules() {
  local tun_name="$1"
  local target_ip="$2"
  local ports_str="$3"
  local plain_ports=()

  IFS=',' read -ra items <<< "$ports_str"
  for item in "${items[@]}"; do
    [[ -z "$item" ]] && continue
    if [[ "$item" == *">"* ]]; then
      local in_p="${item%%>*}"
      local out_p="${item##*>}"
      iptables -w -t nat -I PREROUTING 1 -p tcp --dport "$in_p" -m comment --comment "$tun_name" -j DNAT --to-destination "${target_ip}:${out_p}"
      iptables -w -t nat -I PREROUTING 1 -p udp --dport "$in_p" -m comment --comment "$tun_name" -j DNAT --to-destination "${target_ip}:${out_p}"
    else
      plain_ports+=("$item")
    fi
  done

  if [[ ${#plain_ports[@]} -gt 0 ]]; then
    local joined
    joined=$(IFS=','; echo "${plain_ports[*]}")
    iptables -w -t nat -I PREROUTING 1 -p tcp -m multiport --dports "$joined" -m comment --comment "$tun_name" -j DNAT --to-destination "$target_ip"
    iptables -w -t nat -I PREROUTING 1 -p udp -m multiport --dports "$joined" -m comment --comment "$tun_name" -j DNAT --to-destination "$target_ip"
  fi
}

remove_tunnel_runtime() {
  local conf="$1"
  local TUN_ID="" TUN_NAME="" LOCATION="" IP_IRAN="" IP_FOREIGN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" PORTS="" MTU=""
  # shellcheck disable=SC1090
  source "$conf"
  MTU="${MTU:-$DEFAULT_MTU}"
  local mss=$((MTU - 80))

  if [[ "$LOCATION" == "1" ]]; then
    iptables-save -t nat 2>/dev/null | grep -E "^-A PREROUTING .*--comment \"?${TUN_NAME}\"?([[:space:]]|$)" | sed 's/^-A /-D /' | while read -r rule; do
      # shellcheck disable=SC2086
      eval "iptables -w -t nat $rule" 2>/dev/null || true
    done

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

    while iptables -w -t mangle -D FORWARD -i "$TUN_NAME" -m length --length 0:256 -j TOS --set-tos Minimize-Delay 2>/dev/null; do :; done
    while iptables -w -t mangle -D FORWARD -o "$TUN_NAME" -m length --length 0:256 -j TOS --set-tos Minimize-Delay 2>/dev/null; do :; done
  else
    while iptables -w -t mangle -D POSTROUTING -o "$TUN_NAME" -m length --length 0:256 -j TOS --set-tos Minimize-Delay 2>/dev/null; do :; done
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
    apply_rps "$TUN_NAME"
    sysctl -w "net.ipv4.conf.${TUN_NAME}.rp_filter=0" >/dev/null 2>&1 || true

    iptables -w -C FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || \
      iptables -w -I FORWARD 1 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

    iptables -w -C FORWARD -i "$TUN_NAME" -j ACCEPT 2>/dev/null || iptables -w -A FORWARD -i "$TUN_NAME" -j ACCEPT
    iptables -w -C FORWARD -o "$TUN_NAME" -j ACCEPT 2>/dev/null || iptables -w -A FORWARD -o "$TUN_NAME" -j ACCEPT

    iptables -w -t mangle -C FORWARD -o "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss" 2>/dev/null || \
      iptables -w -t mangle -A FORWARD -o "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss"
    iptables -w -t mangle -C FORWARD -i "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss" 2>/dev/null || \
      iptables -w -t mangle -A FORWARD -i "$TUN_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss"

    iptables -w -t mangle -A FORWARD -i "$TUN_NAME" -m length --length 0:256 -j TOS --set-tos Minimize-Delay 2>/dev/null || true
    iptables -w -t mangle -A FORWARD -o "$TUN_NAME" -m length --length 0:256 -j TOS --set-tos Minimize-Delay 2>/dev/null || true

    apply_port_rules "$TUN_NAME" "$IP_LOCAL_FOREIGN" "$PORTS"

    iptables -w -t nat -C POSTROUTING -o "$TUN_NAME" -j SNAT --to-source "$IP_LOCAL_IRAN" 2>/dev/null || \
      iptables -w -t nat -A POSTROUTING -o "$TUN_NAME" -j SNAT --to-source "$IP_LOCAL_IRAN"

  elif [[ "$LOCATION" == "2" ]]; then
    ip tunnel add "$TUN_NAME" mode gre local "$IP_FOREIGN" remote "$IP_IRAN" ttl 255 key "$TUN_ID" || return 1
    ip link set "$TUN_NAME" mtu "$MTU" up
    ip addr add "${IP_LOCAL_FOREIGN}/30" dev "$TUN_NAME"

    optimize_kernel "2"
    apply_rps "$TUN_NAME"
    sysctl -w "net.ipv4.conf.${TUN_NAME}.rp_filter=0" >/dev/null 2>&1 || true

    iptables -w -t mangle -A POSTROUTING -o "$TUN_NAME" -m length --length 0:256 -j TOS --set-tos Minimize-Delay 2>/dev/null || true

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

watchdog_loop() {
  while true; do
    shopt -s nullglob
    local files=("$CONFIG_DIR"/tun_*.conf)
    shopt -u nullglob

    for conf in "${files[@]}"; do
      local TUN_ID="" TUN_NAME="" LOCATION="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN=""
      # shellcheck disable=SC1090
      source "$conf"

      local target_ip
      if [[ "$LOCATION" == "1" ]]; then
        target_ip="$IP_LOCAL_FOREIGN"
      else
        target_ip="$IP_LOCAL_IRAN"
      fi

      if ! ip link show "$TUN_NAME" >/dev/null 2>&1 || ! ping -I "$TUN_NAME" -c 3 -W 2 "$target_ip" >/dev/null 2>&1; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] $TUN_NAME unresponsive ($target_ip). Rebuilding tunnel..." >> "$WATCHDOG_LOG"
        apply_tunnel "$conf" >/dev/null 2>&1
      fi
    done

    sleep 60
  done
}

manage_watchdog() {
  local status_txt
  if systemctl is-active --quiet neco-watchdog.service 2>/dev/null; then
    status_txt="${GREEN}فعال (ACTIVE)${RESET}"
  else
    status_txt="${RED}غیرفعال (INACTIVE)${RESET}"
  fi

  echo -e "\n${CYAN}--- نگهبان خودکار اتصال (Auto-Heal Watchdog) ---${RESET}"
  echo -e "وضعیت فعلی: $status_txt"
  echo "این سرویس هر ۶۰ ثانیه پینگ داخلی تانل‌ها را بررسی می‌کند و در صورت فریز شدن یا قطعی،"
  echo "همان تانل را بدون نیاز به دخالت دستی بازسازی می‌کند."
  echo "-------------------------------------------------------------------"
  echo "1 - فعال‌سازی و دائمی کردن Watchdog"
  echo "2 - غیرفعال‌سازی Watchdog"
  echo "3 - مشاهده گزارش قطعی‌ها و بازیابی‌ها (Log)"
  echo "0 - بازگشت"
  read -r -p "یک گزینه را انتخاب کنید: " WD_CHOICE

  case "$WD_CHOICE" in
    1)
      cat <<EOF > "$WATCHDOG_SERVICE"
[Unit]
Description=NECO GRE Auto-Heal Watchdog
After=network-online.target neco-gre.service

[Service]
Type=simple
ExecStart=$BIN_PATH --watchdog
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
      systemctl daemon-reload
      systemctl enable --now neco-watchdog.service >/dev/null 2>&1
      echo -e "${GREEN}[+] نگهبان خودکار اتصال فعال شد.${RESET}"
      ;;
    2)
      systemctl disable --now neco-watchdog.service >/dev/null 2>&1 || true
      echo -e "${YELLOW}[*] نگهبان خودکار اتصال غیرفعال شد.${RESET}"
      ;;
    3)
      if [[ -f "$WATCHDOG_LOG" ]]; then
        echo -e "\n${CYAN}--- آخرین ۲۰ رویداد Watchdog ---${RESET}"
        tail -n 20 "$WATCHDOG_LOG"
      else
        echo -e "${YELLOW}هنوز هیچ قطعی یا بازیابی ثبت نشده است.${RESET}"
      fi
      ;;
    *) ;;
  esac
}

select_congestion_control() {
  local cur_cc cur_qdisc avail_cc
  modprobe tcp_bbr 2>/dev/null || true
  cur_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
  cur_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null)
  avail_cc=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null)

  echo -e "\n${CYAN}--- انتخاب الگوریتم کنترل ازدحام (CUBIC / BBR) ---${RESET}"
  echo -e "وضعیت فعلی سرور: ${GREEN}${cur_cc} + ${cur_qdisc}${RESET}"
  echo -e "الگوریتم‌های پشتیبانی‌شده در کرنل: ${YELLOW}${avail_cc}${RESET}"
  echo "-------------------------------------------------------------------"
  echo -e "${GREEN}1 - CUBIC + fq_codel (پیش‌فرض و پیشنهادی برای پایداری و سرعت واقعی)${RESET}"
  echo "    • سازگارترین حالت با اینترنت موبایل ایران و خطوط دارای محدودکننده سرعت."
  echo "    • جلوگیری از نوسان سرعت دانلود و آپلود و قابل اجرا روی تمام سرورها."
  echo ""
  echo -e "${YELLOW}2 - BBR + fq (مناسب برای مسیرهای بین‌المللی دارای پکت‌لاس)${RESET}"
  echo "    • مناسب برای سرور خارج در مسیرهای دارای پکت‌لاس که هسته آن‌ها از BBR پشتیبانی می‌کند."
  echo "-------------------------------------------------------------------"
  read -r -p "یک گزینه را انتخاب کنید (1 یا 2): " CC_CHOICE

  local new_cc=""
  if [[ "$CC_CHOICE" == "1" ]]; then
    new_cc="cubic"
  elif [[ "$CC_CHOICE" == "2" ]]; then
    if ! echo "$avail_cc" | grep -qw "bbr"; then
      echo -e "${RED}[!] هسته این سرور از BBR پشتیبانی نمی‌کند (احتمالاً مجازی‌سازی OpenVZ/LXC است).${RESET}"
      return
    fi
    new_cc="bbr"
  else
    echo -e "${RED}[!] انتخاب نامعتبر است.${RESET}"
    return
  fi

  echo "CC_ALGO=\"$new_cc\"" > "$CC_CONF"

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

  local def_ip
  def_ip=$(get_primary_ip)
  if [[ "$LOCATION" == "1" ]]; then
    read -r -p "Enter IRAN server IP [Default: ${def_ip}]: " IP_IRAN
    IP_IRAN="${IP_IRAN:-$def_ip}"
    read -r -p "Enter FOREIGN server IP: " IP_FOREIGN
  else
    read -r -p "Enter IRAN server IP: " IP_IRAN
    read -r -p "Enter FOREIGN server IP [Default: ${def_ip}]: " IP_FOREIGN
    IP_FOREIGN="${IP_FOREIGN:-$def_ip}"
  fi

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
    echo -e "${YELLOW}Tip: You can enter standard ports (443,8443,2000:3000) or mapped ports (9091>443)${RESET}"
    read -r -p "Enter ports to forward: " PORTS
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
    echo -e "${GREEN}[+] Tunnel $TUN_NAME created, optimized & saved permanently!${RESET}"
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

  printf "%-4s %-9s %-8s %-16s %-13s %-5s %-16s %-15s %-6s\n" "ID" "NAME" "ROLE" "PEER IP" "LOCAL TUN" "MTU" "PORTS" "TRAFFIC(RX/TX)" "STATUS"
  echo "-------------------------------------------------------------------------------------------------------"

  for conf in "${files[@]}"; do
    local TUN_ID="" TUN_NAME="" LOCATION="" IP_IRAN="" IP_FOREIGN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" PORTS="" MTU=""
    # shellcheck disable=SC1090
    source "$conf"
    MTU="${MTU:-$DEFAULT_MTU}"

    local role peer_ip local_tun ports_disp status traffic_disp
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
      local rx_b tx_b
      rx_b=$(cat "/sys/class/net/${TUN_NAME}/statistics/rx_bytes" 2>/dev/null || echo 0)
      tx_b=$(cat "/sys/class/net/${TUN_NAME}/statistics/tx_bytes" 2>/dev/null || echo 0)
      traffic_disp="$(human_bytes "$rx_b")/$(human_bytes "$tx_b")"
    else
      status="${RED}DOWN${RESET}"
      traffic_disp="-"
    fi

    printf "%-4s %-9s %-8s %-16s %-13s %-5s %-16s %-15s %b\n" "$TUN_ID" "$TUN_NAME" "$role" "$peer_ip" "$local_tun" "$MTU" "$ports_disp" "$traffic_disp" "$status"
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
  echo -e "${YELLOW}Format: 443,8443,2000:3000 or mapped 9091>443${RESET}"
  read -r -p "Enter NEW full port list: " NEW_PORTS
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

edit_mtu() {
  list_tunnels || return
  echo ""
  read -r -p "Enter Tunnel ID to edit MTU: " TUN_ID
  local conf="$CONFIG_DIR/tun_${TUN_ID}.conf"

  if [[ ! -f "$conf" ]]; then
    echo -e "${RED}[!] Tunnel ID $TUN_ID not found.${RESET}"
    return
  fi

  local TUN_NAME="" MTU=""
  # shellcheck disable=SC1090
  source "$conf"
  MTU="${MTU:-$DEFAULT_MTU}"

  echo -e "Current MTU for ${CYAN}$TUN_NAME${RESET}: ${YELLOW}$MTU${RESET}"
  read -r -p "Enter NEW MTU (1280-1472, e.g. 1380 or 1400 or 1440): " NEW_MTU
  if ! [[ "$NEW_MTU" =~ ^[0-9]+$ ]] || (( NEW_MTU < 1280 || NEW_MTU > 1472 )); then
    echo -e "${RED}[!] MTU must be between 1280 and 1472.${RESET}"
    return
  fi

  remove_tunnel_runtime "$conf"
  if grep -q '^MTU=' "$conf"; then
    sed -i "s|^MTU=.*|MTU=\"$NEW_MTU\"|" "$conf"
  else
    echo "MTU=\"$NEW_MTU\"" >> "$conf"
  fi

  if apply_tunnel "$conf"; then
    echo -e "${GREEN}[+] MTU updated for $TUN_NAME -> $NEW_MTU (MSS auto-adjusted to $((NEW_MTU - 80)))${RESET}"
  else
    echo -e "${RED}[!] Failed to reapply tunnel $TUN_NAME.${RESET}"
  fi
}

bulk_update_ip() {
  list_tunnels || return
  echo -e "\n${CYAN}--- تغییر دسته‌جمعی آی‌پی سرور (Bulk IP Update) ---${RESET}"
  echo "1 - تغییر آی‌پی سرور ایران (IRAN IP) در تانل‌ها"
  echo "2 - تغییر آی‌پی سرور خارج (FOREIGN IP) در تانل‌ها"
  read -r -p "یک گزینه را انتخاب کنید (1 یا 2): " IP_TYPE

  if [[ "$IP_TYPE" != "1" && "$IP_TYPE" != "2" ]]; then
    echo -e "${RED}[!] انتخاب نامعتبر است.${RESET}"
    return
  fi

  read -r -p "آی‌پی قدیمی را وارد کنید (یا Enter بزنید تا همه تانل‌ها آپدیت شوند): " OLD_IP
  read -r -p "آی‌پی جدید را وارد کنید: " NEW_IP

  if [[ -z "$NEW_IP" ]]; then
    echo -e "${RED}[!] آی‌پی جدید نمی‌تواند خالی باشد.${RESET}"
    return
  fi

  local updated=0
  shopt -s nullglob
  for conf in "$CONFIG_DIR"/tun_*.conf; do
    local IP_IRAN="" IP_FOREIGN="" TUN_NAME=""
    # shellcheck disable=SC1090
    source "$conf"

    if [[ "$IP_TYPE" == "1" ]]; then
      if [[ -z "$OLD_IP" || "$IP_IRAN" == "$OLD_IP" ]]; then
        remove_tunnel_runtime "$conf"
        sed -i "s|^IP_IRAN=.*|IP_IRAN=\"$NEW_IP\"|" "$conf"
        if apply_tunnel "$conf"; then
          echo -e "${GREEN}[+] $TUN_NAME updated (IRAN IP -> $NEW_IP)${RESET}"
          ((updated++))
        fi
      fi
    else
      if [[ -z "$OLD_IP" || "$IP_FOREIGN" == "$OLD_IP" ]]; then
        remove_tunnel_runtime "$conf"
        sed -i "s|^IP_FOREIGN=.*|IP_FOREIGN=\"$NEW_IP\"|" "$conf"
        if apply_tunnel "$conf"; then
          echo -e "${GREEN}[+] $TUN_NAME updated (FOREIGN IP -> $NEW_IP)${RESET}"
          ((updated++))
        fi
      fi
    fi
  done
  shopt -u nullglob

  if [[ "$updated" -eq 0 ]]; then
    echo -e "${YELLOW}[!] هیچ تانلی با مشخصات واردشده پیدا نشد.${RESET}"
  else
    echo -e "${GREEN}[+] تعداد $updated تانل با موفقیت به‌روزرسانی شدند.${RESET}"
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
  if ping -I "$TUN_NAME" -c 3 -W 2 "$target_ip"; then
    echo -e "${GREEN}[+] Tunnel $TUN_NAME is reachable!${RESET}"
  else
    echo -e "${RED}[!] Ping failed. Check that NECO-${TUN_ID} is also set up on the peer server and GRE is not blocked.${RESET}"
  fi
}

check_status() {
  local raw_notrack="OFF" wd_status="OFF"
  iptables -w -t raw -C PREROUTING -p gre -j NOTRACK 2>/dev/null && raw_notrack="ON"
  systemctl is-active --quiet neco-watchdog.service 2>/dev/null && wd_status="ON"

  echo -e "\n${CYAN}--- Performance & Kernel Status ---${RESET}"
  echo -e "IP Forwarding:      ${GREEN}$(sysctl -n net.ipv4.ip_forward 2>/dev/null)${RESET}"
  echo -e "TCP Congestion:     ${GREEN}$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)${RESET}"
  echo -e "Default Qdisc:      ${GREEN}$(sysctl -n net.core.default_qdisc 2>/dev/null)${RESET}"
  echo -e "CPU Cores / Mask:   ${GREEN}$(nproc) cores (RPS Mask: $(get_cpu_mask))${RESET}"
  echo -e "GRE Raw NOTRACK:    ${GREEN}${raw_notrack}${RESET}"
  echo -e "Small-Packet QoS:   ${GREEN}ON (TOS Minimize-Delay <= 256B)${RESET}"
  echo -e "Auto-Heal Watchdog: ${GREEN}${wd_status}${RESET}"
  echo -e "TCP Buffers:        ${YELLOW}Default OS ($(sysctl -n net.ipv4.tcp_wmem 2>/dev/null))${RESET}"
  echo ""
  echo -e "${CYAN}Active NECO Interfaces (MTU & Multi-Core RPS):${RESET}"
  shopt -s nullglob
  local found=0
  for conf in "$CONFIG_DIR"/tun_*.conf; do
    local TUN_NAME=""
    # shellcheck disable=SC1090
    source "$conf"
    if ip link show "$TUN_NAME" >/dev/null 2>&1; then
      found=1
      local cur_mtu rps_val
      cur_mtu=$(ip -o link show "$TUN_NAME" | awk '{for(i=1;i<=NF;i++) if($i=="mtu") print $(i+1)}')
      rps_val=$(cat "/sys/class/net/${TUN_NAME}/queues/rx-0/rps_cpus" 2>/dev/null || echo "N/A")
      echo -e "  ${YELLOW}${TUN_NAME}${RESET} -> MTU: ${GREEN}${cur_mtu}${RESET} | RPS CPU Mask: ${GREEN}${rps_val}${RESET}"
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
elif [[ "$1" == "--watchdog" ]]; then
  watchdog_loop
  exit 0
fi

self_install
setup_systemd

while true; do
  ACTIVE_CC=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null | tr '[:lower:]' '[:upper:]')
  echo -e "${CYAN}"
  echo "========================================="
  echo "      NECO Multi-GRE Manager (Pro)"
  echo "========================================="
  echo -e "${RESET}"
  echo -e "0  - ${GREEN}Connection & Speed Test (تست اتصال و سرعت CUBIC/BBR)${RESET}"
  echo "1  - Add New Tunnel (Supports Port Map 9091>443)"
  echo "2  - List Tunnels, Traffic & Status"
  echo "3  - Edit Tunnel Ports (IRAN)"
  echo "4  - Edit Tunnel MTU (Auto-MSS)"
  echo "5  - Bulk Update Server IP (IRAN / FOREIGN)"
  echo "6  - Test Saved Tunnel Connection"
  echo "7  - Restart / Reapply All Tunnels"
  echo -e "8  - Switch CUBIC / BBR ${YELLOW}[Active: ${ACTIVE_CC}]${RESET}"
  echo "9  - Auto-Heal Watchdog (نگهبان خودکار اتصال)"
  echo "10 - Check Performance & Kernel Status"
  echo "11 - Delete a Tunnel"
  echo "99 - Exit"
  echo ""
  read -r -p "Select an option: " CHOICE

  case "$CHOICE" in
    0) pre_tunnel_test ;;
    1) add_tunnel ;;
    2) list_tunnels ;;
    3) edit_ports ;;
    4) edit_mtu ;;
    5) bulk_update_ip ;;
    6) test_tunnel ;;
    7) restore_all && echo -e "${GREEN}[+] All saved tunnels reapplied & optimized.${RESET}" ;;
    8) select_congestion_control ;;
    9) manage_watchdog ;;
    10) check_status ;;
    11) delete_tunnel ;;
    99) exit 0 ;;
    *) echo -e "${RED}[!] Invalid option.${RESET}" ;;
  esac
  echo ""
  read -r -p "Press Enter to continue..." _
done
# END OF NECO-GRE

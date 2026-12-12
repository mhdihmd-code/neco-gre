#!/bin/bash

CYAN='\033[0;36m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
RESET='\033[0m'

CONFIG_DIR="/etc/neco-gre"
CC_CONF="$CONFIG_DIR/cc.conf"
BIN_PATH="/usr/local/bin/neco-gre"
MUX_BIN="/usr/local/bin/neco-backhaul"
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

detect_server_role() {
  local role="2"
  shopt -s nullglob
  for conf in "$CONFIG_DIR"/tun_*.conf; do
    local LOCATION=""
    # shellcheck disable=SC1090
    source "$conf"
    if [[ "$LOCATION" == "1" ]]; then
      role="1"
      break
    fi
  done
  shopt -u nullglob
  echo "$role"
}

get_saved_cc() {
  local role="${1:-$(detect_server_role)}"
  local CC_ALGO=""
  if [[ -f "$CC_CONF" ]]; then
    # shellcheck disable=SC1090
    source "$CC_CONF"
  fi
  if [[ -n "$CC_ALGO" ]]; then
    echo "$CC_ALGO"
  elif [[ "$role" == "1" ]]; then
    echo "cubic"
  else
    echo "bbr"
  fi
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
Description=NECO Persistent Multi-Transport Tunnels Manager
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

ensure_mux_binary() {
  if [[ -x "$MUX_BIN" ]]; then
    return 0
  fi

  local arch garch
  arch=$(uname -m)
  case "$arch" in
    x86_64|amd64) garch="amd64" ;;
    aarch64|arm64) garch="arm64" ;;
    *)
      echo -e "${RED}[!] Unsupported CPU architecture for TCP Mux: $arch${RESET}"
      return 1
      ;;
  esac

  echo -e "${YELLOW}[*] Downloading TCP Mux (Backhaul) engine for linux_${garch}...${RESET}"
  local asset="backhaul_linux_${garch}.tar.gz"
  local urls=(
    "https://github.com/Musixal/Backhaul/releases/latest/download/${asset}"
    "https://ghfast.top/https://github.com/Musixal/Backhaul/releases/latest/download/${asset}"
    "https://gh-proxy.com/https://github.com/Musixal/Backhaul/releases/latest/download/${asset}"
  )

  rm -rf /tmp/neco-mux-dl
  mkdir -p /tmp/neco-mux-dl

  local downloaded=0
  for u in "${urls[@]}"; do
    if curl -fsSL --connect-timeout 10 --max-time 45 "$u" -o "/tmp/neco-mux-dl/${asset}" 2>/dev/null; then
      if tar -xzf "/tmp/neco-mux-dl/${asset}" -C /tmp/neco-mux-dl 2>/dev/null && [[ -f /tmp/neco-mux-dl/backhaul ]]; then
        mv /tmp/neco-mux-dl/backhaul "$MUX_BIN"
        chmod +x "$MUX_BIN"
        downloaded=1
        break
      fi
    fi
  done

  rm -rf /tmp/neco-mux-dl

  if [[ "$downloaded" -eq 1 ]]; then
    echo -e "${GREEN}[+] TCP Mux engine installed successfully at $MUX_BIN${RESET}"
    return 0
  else
    echo -e "${RED}[!] Failed to download TCP Mux binary (GitHub unreachable).${RESET}"
    echo -e "${YELLOW}[*] You can manually place the backhaul binary at: $MUX_BIN and run chmod +x $MUX_BIN${RESET}"
    return 1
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
  selected_cc=$(get_saved_cc "$role")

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

find_best_mtu() {
  local target_ip="$1"
  if ping -M do -s 1472 -c 1 -W 1 "$target_ip" >/dev/null 2>&1; then
    echo "1472"
    return 0
  fi

  if ! ping -M do -s 1200 -c 1 -W 1 "$target_ip" >/dev/null 2>&1; then
    echo "0"
    return 1
  fi

  local low=1200 high=1471 mid best=1200
  while (( low <= high )); do
    mid=$(( (low + high) / 2 ))
    if ping -M do -s "$mid" -c 1 -W 1 "$target_ip" >/dev/null 2>&1; then
      best=$mid
      low=$(( mid + 1 ))
    else
      high=$(( mid - 1 ))
    fi
  done
  echo "$best"
  return 0
}

get_balanced_mtu() {
  local max_gre_mtu="$1"
  if (( max_gre_mtu <= 0 )); then
    echo "1400"
  elif (( max_gre_mtu >= 1420 )); then
    echo "1400"
  else
    echo $(( max_gre_mtu - 20 ))
  fi
}

cleanup_test_tunnel() {
  ip link set NECO-TEST down 2>/dev/null || true
  ip tunnel del NECO-TEST 2>/dev/null || true
  local saved_cc
  saved_cc=$(get_saved_cc "$(detect_server_role)")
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
  echo -e "\n${CYAN}--- تست اتصال، MTU و سرعت (حالت ترکیبی: خارج BBR / ایران CUBIC) ---${RESET}"
  echo "1 - سرور خارج (FOREIGN - حالت شنود / ابتدا روی خارج اجرا شود)"
  echo "2 - سرور ایران (IRAN - اتصال به خارج، تشخیص MTU و تست سرعت)"
  echo "0 - بازگشت به منو"
  read -r -p "انتخاب (0-2): " T_ROLE

  [[ "$T_ROLE" == "0" ]] && return

  if [[ "$T_ROLE" != "1" && "$T_ROLE" != "2" ]]; then
    echo -e "${RED}[!] انتخاب نامعتبر است.${RESET}"
    return
  fi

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

    set_temp_cc "bbr" || echo -e "${YELLOW}[!] کرنل این سرور از BBR پشتیبانی نمی‌کند؛ روی CUBIC اجرا می‌شود.${RESET}"

    local f_mtu
    f_mtu=$(find_best_mtu "$T_IRAN")
    (( f_mtu <= 0 )) && f_mtu=1440

    modprobe ip_gre 2>/dev/null || true
    cleanup_test_tunnel
    iptables -w -C INPUT -p gre -j ACCEPT 2>/dev/null || iptables -w -I INPUT -p gre -j ACCEPT
    ip tunnel add NECO-TEST mode gre local "$T_FOREIGN" remote "$T_IRAN" ttl 255 key 9999
    ip link set NECO-TEST mtu "$f_mtu" up
    ip addr add 10.254.254.1/30 dev NECO-TEST
    sysctl -w net.ipv4.conf.NECO-TEST.rp_filter=0 >/dev/null 2>&1 || true

    echo -e "\n${GREEN}[+] سرور خارج در حالت شنود قرار گرفت (الگوریتم: $(sysctl -n net.ipv4.tcp_congestion_control) + $(sysctl -n net.core.default_qdisc) | MTU: ${f_mtu})${RESET}"
    echo -e "${YELLOW}[*] حالا روی سرور ایران گزینه 0 و سپس 2 را بزنید.${RESET}"
    echo -e "${YELLOW}[*] پس از پایان تست روی ایران، کلید Ctrl+C را بزنید تا تانل موقت پاک شود.${RESET}\n"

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

    set_temp_cc "cubic"

    echo -e "\n${YELLOW}[1/3] در حال پیدا کردن بهترین MTU مسیر بین دو سرور...${RESET}"
    local max_mtu balanced_mtu active_test_mtu
    max_mtu=$(find_best_mtu "$T_FOREIGN")
    if (( max_mtu > 0 )); then
      balanced_mtu=$(get_balanced_mtu "$max_mtu")
      active_test_mtu="$max_mtu"
      echo -e "${GREEN}[+] بهترین MTU کشف شد -> حداکثر مسیر: ${max_mtu} | پیشنهادی موبایل و گیم: ${balanced_mtu}${RESET}"
    else
      balanced_mtu="1400"
      active_test_mtu="1440"
      echo -e "${YELLOW}[*] تست PMTUD محدود شد؛ تانل تست با MTU استاندارد ${active_test_mtu} ساخته می‌شود.${RESET}"
    fi

    modprobe ip_gre 2>/dev/null || true
    cleanup_test_tunnel
    iptables -w -C INPUT -p gre -j ACCEPT 2>/dev/null || iptables -w -I INPUT -p gre -j ACCEPT
    ip tunnel add NECO-TEST mode gre local "$T_IRAN" remote "$T_FOREIGN" ttl 255 key 9999
    ip link set NECO-TEST mtu "$active_test_mtu" up
    ip addr add 10.254.254.2/30 dev NECO-TEST
    sysctl -w net.ipv4.conf.NECO-TEST.rp_filter=0 >/dev/null 2>&1 || true

    echo -e "\n${YELLOW}[2/3] بررسی اتصال پینگ داخل تانل GRE به سرور خارج...${RESET}"
    if ! ping -I NECO-TEST -c 3 -W 2 10.254.254.1 >/dev/null 2>&1; then
      echo -e "${RED}[!] پینگ داخل GRE برقرار نشد!${RESET}"
      echo -e "${YELLOW}    • مطمئن شوید گزینه 0 -> 1 روی سرور خارج در حال اجراست.${RESET}"
      echo -e "${YELLOW}    • اگر روی خارج فعال است، یعنی دیتاسنتر پروتکل GRE (شماره ۴۷) را مسدود کرده است (از گزینه 1 -> GRE over UDP یا TCP Mux استفاده کنید).${RESET}"
      cleanup_test_tunnel
      return
    fi

    local avg_ping
    avg_ping=$(ping -I NECO-TEST -c 4 -W 2 10.254.254.1 2>/dev/null | awk -F'/' 'END{print $5}')
    echo -e "${GREEN}[+] پروتکل GRE کاملاً باز است! میانگین پینگ داخل تانل: ${avg_ping:-N/A} ms${RESET}"

    echo -e "\n${YELLOW}[3/3] در حال اجرای تست سرعت دانلود و آپلود ترکیبی (حدود ۱۲ ثانیه)...${RESET}"
    local hybrid_out
    hybrid_out=$(run_iperf_pair "10.254.254.1" "$T_PORT")

    echo -e "\n${CYAN}================ نتیجه تست اتصال، MTU و سرعت ================${RESET}"
    echo -e "وضعیت GRE:        ${GREEN}متصل (OK)${RESET} | پینگ داخلی: ${GREEN}${avg_ping:-N/A} ms${RESET}"
    echo -e "حالت ترکیبی:      خارج (${GREEN}BBR + fq${RESET}) ↔ ایران (${GREEN}CUBIC + fq_codel${RESET})"
    if (( max_mtu > 0 )); then
      echo -e "بهترین MTU مسیر:  ${GREEN}${max_mtu}${RESET} (حداکثر سرعت) | ${GREEN}${balanced_mtu}${RESET} (پیشنهادی گیم و اینترنت موبایل)"
    else
      echo -e "بهترین MTU مسیر:  ${GREEN}1400${RESET} (پیشنهادی گیم و موبایل) | ${GREEN}1440${RESET} (پیش‌فرض)"
    fi
    echo -e "سرعت تست‌شده:     دانلود: ${GREEN}${hybrid_out%%|*}${RESET} | آپلود: ${GREEN}${hybrid_out##*|}${RESET}"
    echo -e "${CYAN}==============================================================${RESET}"

    cleanup_test_tunnel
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

build_mux_toml() {
  local toml_path="$1"
  local location="$2"
  local ip_iran="$3"
  local mux_port="$4"
  local mux_token="$5"
  local mux_con="$6"
  local ports_str="$7"

  if [[ "$location" == "1" ]]; then
    cat <<EOF > "$toml_path"
[server]
bind_addr = "0.0.0.0:${mux_port}"
transport = "tcpmux"
token = "${mux_token}"
keepalive_period = 75
nodelay = true
heartbeat = 40
channel_size = 2048
mux_con = ${mux_con}
mux_version = 2
mux_framesize = 32768
mux_recievebuffer = 4194304
mux_streambuffer = 2000000
sniffer = false
web_port = 0
log_level = "info"
ports = [
EOF
    IFS=',' read -ra items <<< "$ports_str"
    local total=${#items[@]}
    local idx=0
    for item in "${items[@]}"; do
      ((idx++))
      [[ -z "$item" ]] && continue
      local formatted="$item"
      if [[ "$formatted" == *">"* ]]; then
        formatted="${formatted/>/=}"
      elif [[ "$formatted" == *":"* ]]; then
        formatted="${formatted/:/-}"
      fi
      if (( idx < total )); then
        echo "  \"${formatted}\"," >> "$toml_path"
      else
        echo "  \"${formatted}\"" >> "$toml_path"
      fi
    done
    echo "]" >> "$toml_path"
  else
    cat <<EOF > "$toml_path"
[client]
remote_addr = "${ip_iran}:${mux_port}"
transport = "tcpmux"
token = "${mux_token}"
connection_pool = ${mux_con}
aggressive_pool = false
keepalive_period = 75
dial_timeout = 10
nodelay = true
retry_interval = 3
mux_version = 2
mux_framesize = 32768
mux_recievebuffer = 4194304
mux_streambuffer = 2000000
sniffer = false
web_port = 0
log_level = "info"
EOF
  fi
}

remove_tunnel_runtime() {
  local conf="$1"
  local TUN_ID="" TUN_NAME="" TRANSPORT="" LOCATION="" IP_IRAN="" IP_FOREIGN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" PORTS="" MTU="" FOU_PORT="" MUX_PORT=""
  # shellcheck disable=SC1090
  source "$conf"
  TRANSPORT="${TRANSPORT:-gre}"
  MTU="${MTU:-$DEFAULT_MTU}"
  local mss=$((MTU - 80))

  if [[ "$TRANSPORT" == "tcpmux" ]]; then
    local svc="neco-mux-${TUN_ID}.service"
    systemctl stop "$svc" 2>/dev/null || true
    systemctl disable "$svc" 2>/dev/null || true
    rm -f "/etc/systemd/system/${svc}" "$CONFIG_DIR/mux_${TUN_ID}.toml"
    systemctl daemon-reload 2>/dev/null || true
    if [[ "$LOCATION" == "1" && -n "$MUX_PORT" ]]; then
      while iptables -w -D INPUT -p tcp --dport "$MUX_PORT" -j ACCEPT 2>/dev/null; do :; done
    fi
    return 0
  fi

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

  if [[ "$TRANSPORT" == "fou" && -n "$FOU_PORT" ]]; then
    local port_in_use=0
    shopt -s nullglob
    for other in "$CONFIG_DIR"/tun_*.conf; do
      [[ "$other" == "$conf" ]] && continue
      local o_tr="" o_fp=""
      o_tr=$(grep -E '^TRANSPORT=' "$other" | cut -d'"' -f2)
      o_fp=$(grep -E '^FOU_PORT=' "$other" | cut -d'"' -f2)
      if [[ "$o_tr" == "fou" && "$o_fp" == "$FOU_PORT" ]]; then
        port_in_use=1
        break
      fi
    done
    shopt -u nullglob

    if [[ "$port_in_use" -eq 0 ]]; then
      ip fou del port "$FOU_PORT" 2>/dev/null || true
      while iptables -w -D INPUT -p udp --dport "$FOU_PORT" -j ACCEPT 2>/dev/null; do :; done
      while iptables -w -t raw -D PREROUTING -p udp --dport "$FOU_PORT" -j NOTRACK 2>/dev/null; do :; done
      while iptables -w -t raw -D OUTPUT -p udp --sport "$FOU_PORT" -j NOTRACK 2>/dev/null; do :; done
    fi
  fi
}

apply_tunnel() {
  local conf="$1"
  local TUN_ID="" TUN_NAME="" TRANSPORT="" LOCATION="" IP_IRAN="" IP_FOREIGN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" PORTS="" MTU="" FOU_PORT="" MUX_PORT="" MUX_CON="" MUX_TOKEN=""
  # shellcheck disable=SC1090
  source "$conf"
  TRANSPORT="${TRANSPORT:-gre}"
  MTU="${MTU:-$DEFAULT_MTU}"
  local mss=$((MTU - 80))

  if [[ "$TRANSPORT" == "tcpmux" ]]; then
    ensure_mux_binary || return 1
    optimize_kernel "$LOCATION"

    MUX_PORT="${MUX_PORT:-$((3080 + TUN_ID))}"
    MUX_CON="${MUX_CON:-8}"
    MUX_TOKEN="${MUX_TOKEN:-neco_mux_${TUN_ID}}"

    local toml_path="$CONFIG_DIR/mux_${TUN_ID}.toml"
    local svc_name="neco-mux-${TUN_ID}.service"
    local svc_path="/etc/systemd/system/${svc_name}"

    build_mux_toml "$toml_path" "$LOCATION" "$IP_IRAN" "$MUX_PORT" "$MUX_TOKEN" "$MUX_CON" "$PORTS"

    if [[ "$LOCATION" == "1" ]]; then
      iptables -w -C INPUT -p tcp --dport "$MUX_PORT" -j ACCEPT 2>/dev/null || \
        iptables -w -I INPUT -p tcp --dport "$MUX_PORT" -j ACCEPT
    else
      iptables -w -C INPUT ! -i NECO+ -p icmp -j DROP 2>/dev/null || \
        iptables -w -A INPUT ! -i NECO+ -p icmp -j DROP
    fi

    cat <<EOF > "$svc_path"
[Unit]
Description=NECO TCP-Mux Tunnel (${TUN_NAME})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$MUX_BIN -c $toml_path
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "$svc_name" >/dev/null 2>&1
    systemctl restart "$svc_name"
    sleep 1
    systemctl is-active --quiet "$svc_name"
    return $?
  fi

  modprobe ip_gre 2>/dev/null || true
  if [[ "$TRANSPORT" == "fou" ]]; then
    modprobe fou 2>/dev/null || {
      echo -e "${RED}[!] Kernel module 'fou' is not available on this server.${RESET}"
      return 1
    }
  fi

  remove_tunnel_runtime "$conf"

  local local_ip remote_ip tun_local_ip
  if [[ "$LOCATION" == "1" ]]; then
    local_ip="$IP_IRAN"
    remote_ip="$IP_FOREIGN"
    tun_local_ip="$IP_LOCAL_IRAN"
  else
    local_ip="$IP_FOREIGN"
    remote_ip="$IP_IRAN"
    tun_local_ip="$IP_LOCAL_FOREIGN"
  fi

  if [[ "$TRANSPORT" == "fou" ]]; then
    FOU_PORT="${FOU_PORT:-4500}"
    iptables -w -C INPUT -p udp --dport "$FOU_PORT" -j ACCEPT 2>/dev/null || \
      iptables -w -I INPUT -p udp --dport "$FOU_PORT" -j ACCEPT
    iptables -w -t raw -C PREROUTING -p udp --dport "$FOU_PORT" -j NOTRACK 2>/dev/null || \
      iptables -w -t raw -I PREROUTING 1 -p udp --dport "$FOU_PORT" -j NOTRACK
    iptables -w -t raw -C OUTPUT -p udp --sport "$FOU_PORT" -j NOTRACK 2>/dev/null || \
      iptables -w -t raw -I OUTPUT 1 -p udp --sport "$FOU_PORT" -j NOTRACK

    ip fou add port "$FOU_PORT" ipproto 47 2>/dev/null || true
    ip tunnel add "$TUN_NAME" mode gre local "$local_ip" remote "$remote_ip" ttl 255 key "$TUN_ID" \
      encap fou encap-sport "$FOU_PORT" encap-dport "$FOU_PORT" || return 1
  else
    iptables -w -C INPUT -p gre -j ACCEPT 2>/dev/null || iptables -w -I INPUT -p gre -j ACCEPT
    ip tunnel add "$TUN_NAME" mode gre local "$local_ip" remote "$remote_ip" ttl 255 key "$TUN_ID" || return 1
  fi

  ip link set "$TUN_NAME" mtu "$MTU" up
  ip addr add "${tun_local_ip}/30" dev "$TUN_NAME"

  optimize_kernel "$LOCATION"
  apply_rps "$TUN_NAME"
  sysctl -w "net.ipv4.conf.${TUN_NAME}.rp_filter=0" >/dev/null 2>&1 || true

  if [[ "$LOCATION" == "1" ]]; then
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
  else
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
      local TUN_ID="" TUN_NAME="" TRANSPORT="" LOCATION="" IP_IRAN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" MUX_PORT=""
      # shellcheck disable=SC1090
      source "$conf"
      TRANSPORT="${TRANSPORT:-gre}"

      if [[ "$TRANSPORT" == "tcpmux" ]]; then
        local svc="neco-mux-${TUN_ID}.service"
        local need_restart=0
        if ! systemctl is-active --quiet "$svc" 2>/dev/null; then
          need_restart=1
        elif [[ "$LOCATION" == "2" ]]; then
          local est
          est=$(ss -tn state established "dst ${IP_IRAN}:${MUX_PORT}" 2>/dev/null | grep -c "$MUX_PORT" || true)
          (( est == 0 )) && need_restart=1
        fi

        if [[ "$need_restart" -eq 1 ]]; then
          echo "[$(date '+%Y-%m-%d %H:%M:%S')] $TUN_NAME (TCP-Mux) unhealthy. Restarting service..." >> "$WATCHDOG_LOG"
          systemctl restart "$svc" >/dev/null 2>&1
        fi
      else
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
  echo "این سرویس هر ۶۰ ثانیه سلامت تمام تانل‌ها (GRE، FOU و TCP-Mux) را بررسی می‌کند"
  echo "و در صورت فریز شدن یا قطعی، همان تانل را بدون دخالت دستی بازسازی می‌کند."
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
Description=NECO Multi-Transport Auto-Heal Watchdog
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
  echo -e "${GREEN}1 - CUBIC + fq_codel (پیشنهادی و پیش‌فرض سرور ایران)${RESET}"
  echo "    • بهترین گزینه برای سرور ایران جهت حفظ سرعت آپلود بالا و جلوگیری از برخورد با محدودکننده اپراتور."
  echo ""
  echo -e "${YELLOW}2 - BBR + fq (پیشنهادی و پیش‌فرض سرور خارج)${RESET}"
  echo "    • بهترین گزینه برای سرور خارج جهت ارسال پرسرعت دانلود در مسیرهای بین‌المللی دارای پینگ بالا."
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
  optimize_kernel "$(detect_server_role)"
  echo -e "${GREEN}[+] الگوریتم شبکه با موفقیت روی $(sysctl -n net.ipv4.tcp_congestion_control) + $(sysctl -n net.core.default_qdisc) تنظیم و دائمی شد.${RESET}"
}

add_tunnel() {
  echo -e "\n${CYAN}--- Add New NECO Tunnel ---${RESET}"
  echo "Select Transport Protocol:"
  echo -e "1 - ${GREEN}GRE (Raw Kernel - Protocol 47)${RESET}     -> کم‌ترین تأخیر و مناسب گیم (در صورت باز بودن GRE)"
  echo -e "2 - ${CYAN}GRE over UDP / FOU (Kernel UDP)${RESET}    -> عبور از بلاک پروتکل ۴۷ بدون افت پینگ"
  echo -e "3 - ${YELLOW}TCP Mux (smux v2 / Multi-TCP)${RESET}      -> عبور از بلاک کامل UDP و GRE"
  read -r -p "Enter transport (1-3) [Default: 1]: " TR_CHOICE
  TR_CHOICE="${TR_CHOICE:-1}"

  local TRANSPORT=""
  case "$TR_CHOICE" in
    1) TRANSPORT="gre" ;;
    2) TRANSPORT="fou" ;;
    3) TRANSPORT="tcpmux" ;;
    *)
      echo -e "${RED}[!] Invalid transport selection.${RESET}"
      return
      ;;
  esac

  echo -e "\nSelect server location:"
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

  local MTU="$DEFAULT_MTU" FOU_PORT="" MUX_PORT="" MUX_CON="8" MUX_TOKEN=""

  if [[ "$TRANSPORT" == "fou" ]]; then
    read -r -p "Enter FOU UDP Port (same on both servers) [Default: 4500]: " FOU_PORT
    FOU_PORT="${FOU_PORT:-4500}"
    if ! [[ "$FOU_PORT" =~ ^[0-9]+$ ]] || (( FOU_PORT < 1 || FOU_PORT > 65535 )); then
      echo -e "${RED}[!] Invalid UDP port.${RESET}"
      return
    fi
    read -r -p "Enter MTU (1280-1464, press Enter for default 1420): " MTU
    MTU="${MTU:-1420}"
    if ! [[ "$MTU" =~ ^[0-9]+$ ]] || (( MTU < 1280 || MTU > 1464 )); then
      echo -e "${RED}[!] MTU for FOU must be between 1280 and 1464.${RESET}"
      return
    fi
  elif [[ "$TRANSPORT" == "gre" ]]; then
    read -r -p "Enter MTU (1280-1472, press Enter for default ${DEFAULT_MTU}): " MTU
    MTU="${MTU:-$DEFAULT_MTU}"
    if ! [[ "$MTU" =~ ^[0-9]+$ ]] || (( MTU < 1280 || MTU > 1472 )); then
      echo -e "${RED}[!] MTU must be between 1280 and 1472.${RESET}"
      return
    fi
  elif [[ "$TRANSPORT" == "tcpmux" ]]; then
    local def_mux_port=$((3080 + TUN_ID))
    read -r -p "Enter TCP Mux Tunnel Port (same on both servers) [Default: ${def_mux_port}]: " MUX_PORT
    MUX_PORT="${MUX_PORT:-$def_mux_port}"
    if ! [[ "$MUX_PORT" =~ ^[0-9]+$ ]] || (( MUX_PORT < 1 || MUX_PORT > 65535 )); then
      echo -e "${RED}[!] Invalid TCP Mux port.${RESET}"
      return
    fi
    read -r -p "Enter Mux Concurrent Connections (mux_con) [Default: 8]: " MUX_CON
    MUX_CON="${MUX_CON:-8}"
    if ! [[ "$MUX_CON" =~ ^[0-9]+$ ]] || (( MUX_CON < 1 || MUX_CON > 64 )); then
      echo -e "${RED}[!] mux_con must be between 1 and 64.${RESET}"
      return
    fi
    MUX_TOKEN="neco_mux_${TUN_ID}"
  fi

  local PORTS=""
  if [[ "$LOCATION" == "1" ]]; then
    echo -e "${YELLOW}Tip: Enter standard ports (443,8443,2000:3000) or mapped ports (9091>443)${RESET}"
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
TRANSPORT="$TRANSPORT"
LOCATION="$LOCATION"
IP_IRAN="$IP_IRAN"
IP_FOREIGN="$IP_FOREIGN"
IP_LOCAL_IRAN="$IP_LOCAL_IRAN"
IP_LOCAL_FOREIGN="$IP_LOCAL_FOREIGN"
PORTS="$PORTS"
MTU="$MTU"
FOU_PORT="$FOU_PORT"
MUX_PORT="$MUX_PORT"
MUX_CON="$MUX_CON"
MUX_TOKEN="$MUX_TOKEN"
EOF

  if apply_tunnel "$conf"; then
    setup_systemd
    echo -e "${GREEN}[+] Tunnel $TUN_NAME (${TRANSPORT^^}) created, optimized & saved permanently!${RESET}"
    if [[ "$TRANSPORT" == "tcpmux" ]]; then
      echo -e "${YELLOW}    Mode: TCP Mux (smux v2, mux_con=${MUX_CON}) | Tunnel Port: ${MUX_PORT} | Ports: ${PORTS:-Client}${RESET}"
    elif [[ "$LOCATION" == "1" ]]; then
      echo -e "${YELLOW}    Local: $IP_LOCAL_IRAN <-> Remote: $IP_LOCAL_FOREIGN | MTU: $MTU | Ports: $PORTS${RESET}"
    else
      echo -e "${YELLOW}    Local: $IP_LOCAL_FOREIGN <-> Remote: $IP_LOCAL_IRAN | MTU: $MTU${RESET}"
    fi
  else
    remove_tunnel_runtime "$conf"
    rm -f "$conf"
    echo -e "${RED}[!] Failed to create tunnel $TUN_NAME. Check parameters or network connectivity.${RESET}"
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

  printf "%-4s %-8s %-11s %-8s %-16s %-13s %-15s %-15s %-6s\n" "ID" "NAME" "TYPE" "ROLE" "PEER IP" "LOCAL/INFO" "PORTS" "TRAFFIC/CONN" "STATUS"
  echo "------------------------------------------------------------------------------------------------------------"

  for conf in "${files[@]}"; do
    local TUN_ID="" TUN_NAME="" TRANSPORT="" LOCATION="" IP_IRAN="" IP_FOREIGN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" PORTS="" MTU="" FOU_PORT="" MUX_PORT="" MUX_CON=""
    # shellcheck disable=SC1090
    source "$conf"
    TRANSPORT="${TRANSPORT:-gre}"
    MTU="${MTU:-$DEFAULT_MTU}"

    local type_disp role peer_ip local_disp ports_disp status traffic_disp
    if [[ "$TRANSPORT" == "fou" ]]; then
      type_disp="FOU:${FOU_PORT}"
    elif [[ "$TRANSPORT" == "tcpmux" ]]; then
      type_disp="MUX:${MUX_PORT}"
    else
      type_disp="GRE"
    fi

    if [[ "$LOCATION" == "1" ]]; then
      role="IRAN"
      peer_ip="$IP_FOREIGN"
      ports_disp="$PORTS"
      if [[ "$TRANSPORT" == "tcpmux" ]]; then
        local_disp="pool:${MUX_CON:-8}"
      else
        local_disp="$IP_LOCAL_IRAN"
      fi
    else
      role="FOREIGN"
      peer_ip="$IP_IRAN"
      ports_disp="-"
      if [[ "$TRANSPORT" == "tcpmux" ]]; then
        local_disp="pool:${MUX_CON:-8}"
      else
        local_disp="$IP_LOCAL_FOREIGN"
      fi
    fi

    if [[ "$TRANSPORT" == "tcpmux" ]]; then
      if systemctl is-active --quiet "neco-mux-${TUN_ID}.service" 2>/dev/null; then
        status="${GREEN}UP${RESET}"
        local est_cnt
        est_cnt=$(ss -tn state established "( sport = :${MUX_PORT} or dport = :${MUX_PORT} )" 2>/dev/null | grep -c "$MUX_PORT" || true)
        traffic_disp="${est_cnt} mux links"
      else
        status="${RED}DOWN${RESET}"
        traffic_disp="-"
      fi
    else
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
    fi

    printf "%-4s %-8s %-11s %-8s %-16s %-13s %-15s %-15s %b\n" "$TUN_ID" "$TUN_NAME" "$type_disp" "$role" "$peer_ip" "$local_disp" "$ports_disp" "$traffic_disp" "$status"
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

  local TUN_NAME="" MTU="" TRANSPORT=""
  # shellcheck disable=SC1090
  source "$conf"
  TRANSPORT="${TRANSPORT:-gre}"
  MTU="${MTU:-$DEFAULT_MTU}"

  if [[ "$TRANSPORT" == "tcpmux" ]]; then
    echo -e "${YELLOW}[!] $TUN_NAME uses TCP Mux (user-space smux v2 with framesize 32768) and does not use a kernel MTU.${RESET}"
    return
  fi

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
  echo -e "${GREEN}[+] Tunnel NECO-${TUN_ID} and all associated services/rules were removed permanently.${RESET}"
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

  local TRANSPORT="" LOCATION="" IP_IRAN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" TUN_NAME="" MUX_PORT=""
  # shellcheck disable=SC1090
  source "$conf"
  TRANSPORT="${TRANSPORT:-gre}"

  if [[ "$TRANSPORT" == "tcpmux" ]]; then
    local svc="neco-mux-${TUN_ID}.service"
    if ! systemctl is-active --quiet "$svc" 2>/dev/null; then
      echo -e "${RED}[!] Service $svc is NOT running.${RESET}"
      return
    fi
    local est_cnt
    est_cnt=$(ss -tn state established "( sport = :${MUX_PORT} or dport = :${MUX_PORT} )" 2>/dev/null | grep -c "$MUX_PORT" || true)
    if (( est_cnt > 0 )); then
      echo -e "${GREEN}[+] TCP Mux tunnel $TUN_NAME is ACTIVE with ${est_cnt} established mux connections on port ${MUX_PORT}!${RESET}"
    else
      echo -e "${YELLOW}[!] Service $svc is running, but 0 active mux connections detected on port ${MUX_PORT}. Ensure peer server is configured.${RESET}"
    fi
    return
  fi

  local target_ip
  if [[ "$LOCATION" == "1" ]]; then
    target_ip="$IP_LOCAL_FOREIGN"
  else
    target_ip="$IP_LOCAL_IRAN"
  fi

  echo -e "${YELLOW}[*] Pinging peer internal IP ($target_ip) via $TUN_NAME (${TRANSPORT^^})...${RESET}"
  if ping -I "$TUN_NAME" -c 3 -W 2 "$target_ip"; then
    echo -e "${GREEN}[+] Tunnel $TUN_NAME is reachable!${RESET}"
  else
    echo -e "${RED}[!] Ping failed. Check that NECO-${TUN_ID} is set up on the peer server with the same transport/port.${RESET}"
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
  echo -e "${CYAN}Active NECO Tunnels (Kernel & TCP-Mux):${RESET}"
  shopt -s nullglob
  local found=0
  for conf in "$CONFIG_DIR"/tun_*.conf; do
    local TUN_ID="" TUN_NAME="" TRANSPORT="" FOU_PORT="" MUX_PORT="" MUX_CON=""
    # shellcheck disable=SC1090
    source "$conf"
    TRANSPORT="${TRANSPORT:-gre}"

    if [[ "$TRANSPORT" == "tcpmux" ]]; then
      if systemctl is-active --quiet "neco-mux-${TUN_ID}.service" 2>/dev/null; then
        found=1
        echo -e "  ${YELLOW}${TUN_NAME}${RESET} [TCP-MUX] -> Port: ${GREEN}${MUX_PORT}${RESET} | Pool: ${GREEN}${MUX_CON:-8}${RESET} | smux v2 (nodelay=true)"
      fi
    elif ip link show "$TUN_NAME" >/dev/null 2>&1; then
      found=1
      local cur_mtu rps_val label
      cur_mtu=$(ip -o link show "$TUN_NAME" | awk '{for(i=1;i<=NF;i++) if($i=="mtu") print $(i+1)}')
      rps_val=$(cat "/sys/class/net/${TUN_NAME}/queues/rx-0/rps_cpus" 2>/dev/null || echo "N/A")
      label="GRE"
      [[ "$TRANSPORT" == "fou" ]] && label="FOU-UDP:${FOU_PORT}"
      echo -e "  ${YELLOW}${TUN_NAME}${RESET} [${label}] -> MTU: ${GREEN}${cur_mtu}${RESET} | RPS CPU Mask: ${GREEN}${rps_val}${RESET}"
    fi
  done
  shopt -u nullglob
  if [[ "$found" -eq 0 ]]; then
    echo -e "  ${YELLOW}No active NECO tunnels found.${RESET}"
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
  echo -e "0  - ${GREEN}Connection, MTU & Speed Test (تست اتصال و سرعت ترکیبی)${RESET}"
  echo "1  - Add New Tunnel (GRE / GRE-over-UDP FOU / TCP-Mux)"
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

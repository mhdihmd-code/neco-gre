#!/bin/bash

CYAN='\033[0;36m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
RESET='\033[0m'

CONFIG_DIR="/etc/neco-gre"
CC_CONF="$CONFIG_DIR/cc.conf"
FAILOVER_CONF="$CONFIG_DIR/failover.conf"
BIN_PATH="/usr/local/bin/neco-gre"
REPO_RAW_URL="https://raw.githubusercontent.com/mhdihmd-code/neco-gre/main/neco-gre.sh"
SERVICE_PATH="/etc/systemd/system/neco-gre.service"
WATCHDOG_SERVICE="/etc/systemd/system/neco-watchdog.service"
WATCHDOG_LOG="/var/log/neco-watchdog.log"
SYSCTL_PATH="/etc/sysctl.d/99-neco-gre.conf"
LIMITS_PATH="/etc/security/limits.d/99-neco-limits.conf"
DEFAULT_MTU="1440"

if [[ $EUID -ne 0 ]]; then
  echo -e "${RED}[!] Please run this script as root (use sudo).${RESET}"
  exit 1
fi

mkdir -p "$CONFIG_DIR"

cleanup_legacy_artifacts() {
  shopt -s nullglob
  for svc_file in /etc/systemd/system/neco-tcp-*.service /etc/systemd/system/neco-mux-*.service; do
    local sname
    sname=$(basename "$svc_file")
    systemctl stop "$sname" 2>/dev/null || true
    systemctl disable "$sname" 2>/dev/null || true
    rm -f "$svc_file"
  done
  shopt -u nullglob
  rm -f /usr/local/bin/neco-tcp /usr/local/bin/neco-backhaul "$CONFIG_DIR"/tcp_*.toml "$CONFIG_DIR"/mux_*.toml
  systemctl daemon-reload 2>/dev/null || true
}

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

get_primary_iface() {
  ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}'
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

ensure_haproxy() {
  if command -v haproxy >/dev/null 2>&1; then
    return 0
  fi

  echo -e "${YELLOW}[*] Installing HAProxy for zero-copy Proxy-Protocol relay...${RESET}"
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -qq && apt-get install -y -qq haproxy >/dev/null 2>&1
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q haproxy >/dev/null 2>&1
  fi

  if command -v haproxy >/dev/null 2>&1; then
    systemctl disable --now haproxy >/dev/null 2>&1 || true
    echo -e "${GREEN}[+] HAProxy installed successfully.${RESET}"
    return 0
  else
    echo -e "${RED}[!] Failed to install HAProxy. Install manually: apt install -y haproxy${RESET}"
    return 1
  fi
}

apply_rps_xps() {
  local dev="$1"
  [[ -z "$dev" || ! -d "/sys/class/net/$dev" ]] && return
  local mask
  mask=$(get_cpu_mask)
  for rxq in /sys/class/net/"$dev"/queues/rx-*; do
    if [[ -d "$rxq" ]]; then
      echo "$mask" > "$rxq/rps_cpus" 2>/dev/null || true
      echo 4096 > "$rxq/rps_flow_cnt" 2>/dev/null || true
    fi
  done
  for txq in /sys/class/net/"$dev"/queues/tx-*; do
    if [[ -d "$txq" ]]; then
      echo "$mask" > "$txq/xps_cpus" 2>/dev/null || true
    fi
  done
}

optimize_nic_offload() {
  local target_qdisc="${1:-fq_codel}"
  local wan_dev
  wan_dev=$(get_primary_iface)
  if [[ -n "$wan_dev" ]]; then
    apply_rps_xps "$wan_dev"
    tc qdisc replace dev "$wan_dev" root "$target_qdisc" 2>/dev/null || true
    if command -v ethtool >/dev/null 2>&1; then
      ethtool -K "$wan_dev" gro on gso on 2>/dev/null || true
      ethtool -K "$wan_dev" lro off 2>/dev/null || true
    fi
  fi
}

optimize_cpu_and_limits() {
  for gov in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
    [[ -w "$gov" ]] && echo "performance" > "$gov" 2>/dev/null || true
  done

  if [[ ! -f "$LIMITS_PATH" ]]; then
    cat <<EOF > "$LIMITS_PATH"
* soft nofile 1048576
* hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
EOF
  fi
  ulimit -n 1048576 2>/dev/null || true
}

apply_tunnel_qos_qdisc() {
  local dev="$1"
  tc qdisc del dev "$dev" root 2>/dev/null || true
  if tc qdisc add dev "$dev" root handle 1: prio bands 3 2>/dev/null; then
    tc qdisc add dev "$dev" parent 1:1 handle 10: fq_codel 2>/dev/null || true
    tc qdisc add dev "$dev" parent 1:2 handle 20: fq_codel 2>/dev/null || true
    tc qdisc add dev "$dev" parent 1:3 handle 30: fq_codel 2>/dev/null || true
    tc filter add dev "$dev" protocol ip parent 1:0 prio 1 u32 match ip tos 0x10 0xff flowid 1:1 2>/dev/null || true
  fi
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
  local selected_cc qdisc cc ram_mb ct_max ct_hash ip_fwd_val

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

  modprobe nf_conntrack 2>/dev/null || true
  ram_mb=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 1024)
  if (( ram_mb >= 3500 )); then
    ct_max=524288
  elif (( ram_mb >= 1500 )); then
    ct_max=262144
  else
    ct_max=131072
  fi
  ct_hash=$((ct_max / 4))
  echo "$ct_hash" > /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null || true

  if [[ "$role" == "1" ]]; then
    ip_fwd_val="1"
  else
    ip_fwd_val="0"
  fi

  # Note: Socket buffers (tcp_rmem/tcp_wmem) remain at OS defaults to prevent ISP policer drops
  cat <<EOF > "$SYSCTL_PATH"
# NECO Multi-GRE Ultra Performance Config
net.ipv4.ip_forward = $ip_fwd_val
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 0
net.core.default_qdisc = $qdisc
net.ipv4.tcp_congestion_control = $cc
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_notsent_lowat = 16384
net.ipv4.tcp_fastopen = 3
net.ipv4.ip_local_port_range = 10240 65535
net.core.somaxconn = 16384
net.ipv4.tcp_max_syn_backlog = 16384
net.core.rps_sock_flow_entries = 32768
net.core.netdev_max_backlog = 8192
net.core.netdev_budget = 600
net.core.netdev_budget_usecs = 8000
fs.file-max = 1048576
net.netfilter.nf_conntrack_max = $ct_max
net.netfilter.nf_conntrack_acct = 0
net.netfilter.nf_conntrack_checksum = 0
net.netfilter.nf_conntrack_tcp_timeout_time_wait = 30
net.netfilter.nf_conntrack_tcp_timeout_fin_wait = 30
net.netfilter.nf_conntrack_tcp_timeout_close_wait = 30
net.netfilter.nf_conntrack_udp_timeout = 30
net.netfilter.nf_conntrack_udp_timeout_stream = 60
EOF

  sysctl -p "$SYSCTL_PATH" >/dev/null 2>&1 || true

  iptables -w -t raw -C PREROUTING -p gre -j NOTRACK 2>/dev/null || \
    iptables -w -t raw -I PREROUTING 1 -p gre -j NOTRACK
  iptables -w -t raw -C OUTPUT -p gre -j NOTRACK 2>/dev/null || \
    iptables -w -t raw -I OUTPUT 1 -p gre -j NOTRACK
  iptables -w -t raw -C PREROUTING -i lo -j NOTRACK 2>/dev/null || \
    iptables -w -t raw -I PREROUTING 1 -i lo -j NOTRACK
  iptables -w -t raw -C OUTPUT -o lo -j NOTRACK 2>/dev/null || \
    iptables -w -t raw -I OUTPUT 1 -o lo -j NOTRACK

  optimize_nic_offload "$qdisc"
  optimize_cpu_and_limits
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
  ip link del NECO-TEST 2>/dev/null || true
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
  echo -e "\n${CYAN}--- تست اتصال، MTU و سرعت GRE (حالت ترکیبی: خارج BBR / ایران CUBIC) ---${RESET}"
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
    ip link add name NECO-TEST type gre local "$T_FOREIGN" remote "$T_IRAN" ttl 255 key 9999
    ip link set NECO-TEST mtu "$f_mtu" txqueuelen 2000 up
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
    ip link add name NECO-TEST type gre local "$T_IRAN" remote "$T_FOREIGN" ttl 255 key 9999
    ip link set NECO-TEST mtu "$active_test_mtu" txqueuelen 2000 up
    ip addr add 10.254.254.2/30 dev NECO-TEST
    sysctl -w net.ipv4.conf.NECO-TEST.rp_filter=0 >/dev/null 2>&1 || true

    echo -e "\n${YELLOW}[2/3] بررسی اتصال پینگ داخل تانل GRE به سرور خارج...${RESET}"
    if ! ping -I NECO-TEST -c 3 -W 2 10.254.254.1 >/dev/null 2>&1; then
      echo -e "${RED}[!] پینگ داخل GRE برقرار نشد!${RESET}"
      echo -e "${YELLOW}    • مطمئن شوید گزینه 0 -> 1 روی سرور خارج در حال اجراست.${RESET}"
      echo -e "${YELLOW}    • اگر روی خارج فعال است، پروتکل GRE (شماره ۴۷) در دیتاسنتر مسدود است.${RESET}"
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

clear_nat_tag() {
  local tag="$1"
  local safe_tag="${tag//[^a-zA-Z0-9_-]/_}"
  local svc_name="neco-haproxy-${safe_tag}.service"

  if systemctl list-unit-files 2>/dev/null | grep -q "$svc_name"; then
    systemctl stop "$svc_name" 2>/dev/null || true
    systemctl disable "$svc_name" 2>/dev/null || true
    rm -f "/etc/systemd/system/${svc_name}"
    systemctl daemon-reload 2>/dev/null || true
  fi
  rm -f "$CONFIG_DIR/haproxy_${safe_tag}.cfg"

  iptables-save -t nat 2>/dev/null | grep -E "^-A PREROUTING .*--comment \"?${tag}\"?([[:space:]]|$)" | sed 's/^-A /-D /' | while read -r rule; do
    # shellcheck disable=SC2086
    eval "iptables -w -t nat $rule" 2>/dev/null || true
  done
}

setup_proxy_proto_relay() {
  local comment_tag="$1"
  local target_ip="$2"
  local ports_str="$3"

  ensure_haproxy || return 1

  local safe_tag="${comment_tag//[^a-zA-Z0-9_-]/_}"
  local cfg_path="$CONFIG_DIR/haproxy_${safe_tag}.cfg"
  local svc_name="neco-haproxy-${safe_tag}.service"
  local svc_path="/etc/systemd/system/${svc_name}"
  local threads
  threads=$(nproc 2>/dev/null || echo 1)

  cat <<EOF > "$cfg_path"
global
    maxconn 65535
    nbthread ${threads}
    tune.bufsize 32768

defaults
    mode tcp
    option splice-auto
    option tcp-smart-accept
    option tcp-smart-connect
    option dontlognull
    timeout connect 5s
    timeout client 60s
    timeout server 60s
EOF

  local idx=0
  IFS=',' read -ra items <<< "$ports_str"
  for item in "${items[@]}"; do
    [[ -z "$item" ]] && continue
    ((idx++))
    if [[ "$item" == *">"* ]]; then
      local in_p="${item%%>*}"
      local out_p="${item##*>}"
      cat <<EOF >> "$cfg_path"

listen neco_${safe_tag}_${idx}
    bind 0.0.0.0:${in_p}
    server foreign ${target_ip}:${out_p} send-proxy
EOF
    elif [[ "$item" == *":"* ]]; then
      local range_p="${item/:/-}"
      cat <<EOF >> "$cfg_path"

listen neco_${safe_tag}_${idx}
    bind 0.0.0.0:${range_p}
    server foreign ${target_ip} send-proxy
EOF
    else
      cat <<EOF >> "$cfg_path"

listen neco_${safe_tag}_${idx}
    bind 0.0.0.0:${item}
    server foreign ${target_ip}:${item} send-proxy
EOF
    fi
  done

  if ! haproxy -c -f "$cfg_path" >/dev/null 2>&1; then
    echo -e "${RED}[!] Invalid HAProxy configuration generated for $comment_tag.${RESET}"
    return 1
  fi

  cat <<EOF > "$svc_path"
[Unit]
Description=NECO Proxy-Protocol Relay (${comment_tag})
After=network-online.target neco-gre.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/sbin/haproxy -Ws -f $cfg_path
ExecReload=/bin/kill -USR2 \$MAINPID
Restart=always
RestartSec=2
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable "$svc_name" >/dev/null 2>&1
  systemctl restart "$svc_name"
  sleep 1
  systemctl is-active --quiet "$svc_name"
}

apply_port_rules() {
  local comment_tag="$1"
  local target_ip="$2"
  local ports_str="$3"
  local mode="${4:-0}"
  local plain_ports=()

  if [[ "$mode" == "2" ]]; then
    setup_proxy_proto_relay "$comment_tag" "$target_ip" "$ports_str" || return 1
  fi

  IFS=',' read -ra items <<< "$ports_str"
  for item in "${items[@]}"; do
    [[ -z "$item" ]] && continue
    if [[ "$item" == *">"* ]]; then
      local in_p="${item%%>*}"
      local out_p="${item##*>}"
      if [[ "$mode" != "2" ]]; then
        iptables -w -t nat -I PREROUTING 1 -p tcp --dport "$in_p" -m comment --comment "$comment_tag" -j DNAT --to-destination "${target_ip}:${out_p}"
      fi
      iptables -w -t nat -I PREROUTING 1 -p udp --dport "$in_p" -m comment --comment "$comment_tag" -j DNAT --to-destination "${target_ip}:${out_p}"
    else
      plain_ports+=("$item")
    fi
  done

  if [[ ${#plain_ports[@]} -gt 0 ]]; then
    local joined
    joined=$(IFS=','; echo "${plain_ports[*]}")
    if [[ "$mode" != "2" ]]; then
      iptables -w -t nat -I PREROUTING 1 -p tcp -m multiport --dports "$joined" -m comment --comment "$comment_tag" -j DNAT --to-destination "$target_ip"
    fi
    iptables -w -t nat -I PREROUTING 1 -p udp -m multiport --dports "$joined" -m comment --comment "$comment_tag" -j DNAT --to-destination "$target_ip"
  fi
  return 0
}

remove_tunnel_runtime() {
  local conf="$1"
  local TUN_ID="" TUN_NAME="" LOCATION="" IP_IRAN="" IP_FOREIGN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" PORTS="" MTU=""
  # shellcheck disable=SC1090
  source "$conf"
  MTU="${MTU:-$DEFAULT_MTU}"
  local mss=$((MTU - 80))
  local rt_table=$((1000 + TUN_ID))

  if [[ "$LOCATION" == "1" ]]; then
    clear_nat_tag "$TUN_NAME"
    clear_nat_tag "${TUN_NAME}-FO"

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

  # Clean Real-IP Policy Routing rules if present
  while iptables -w -t mangle -D PREROUTING -i "$TUN_NAME" -j CONNMARK --set-mark "$rt_table" 2>/dev/null; do :; done
  while iptables -w -t mangle -D OUTPUT -m connmark --mark "$rt_table" -j CONNMARK --restore-mark 2>/dev/null; do :; done
  while ip rule del fwmark "$rt_table" table "$rt_table" 2>/dev/null; do :; done
  ip route flush table "$rt_table" 2>/dev/null || true

  tc qdisc del dev "$TUN_NAME" root 2>/dev/null || true
  ip link set "$TUN_NAME" down 2>/dev/null || true
  ip link del "$TUN_NAME" 2>/dev/null || true
  ip tunnel del "$TUN_NAME" 2>/dev/null || true
}

apply_tunnel() {
  local conf="$1"
  local TUN_ID="" TUN_NAME="" LOCATION="" IP_IRAN="" IP_FOREIGN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" PORTS="" MTU="" REAL_IP=""
  # shellcheck disable=SC1090
  source "$conf"
  MTU="${MTU:-$DEFAULT_MTU}"
  REAL_IP="${REAL_IP:-0}"
  local mss=$((MTU - 80))
  local rt_table=$((1000 + TUN_ID))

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

  modprobe ip_gre 2>/dev/null || true
  iptables -w -C INPUT -p gre -j ACCEPT 2>/dev/null || iptables -w -I INPUT -p gre -j ACCEPT
  ip link add name "$TUN_NAME" type gre local "$local_ip" remote "$remote_ip" ttl 255 key "$TUN_ID" || return 1

  ip link set "$TUN_NAME" mtu "$MTU" txqueuelen 2000 up
  ip addr add "${tun_local_ip}/30" dev "$TUN_NAME"

  optimize_kernel "$LOCATION"
  apply_rps_xps "$TUN_NAME"
  apply_tunnel_qos_qdisc "$TUN_NAME"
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

    apply_port_rules "$TUN_NAME" "$IP_LOCAL_FOREIGN" "$PORTS" "$REAL_IP" || return 1

    if [[ "$REAL_IP" != "1" ]]; then
      iptables -w -t nat -C POSTROUTING -o "$TUN_NAME" -j SNAT --to-source "$IP_LOCAL_IRAN" 2>/dev/null || \
        iptables -w -t nat -A POSTROUTING -o "$TUN_NAME" -j SNAT --to-source "$IP_LOCAL_IRAN"
    fi
  else
    iptables -w -t mangle -A POSTROUTING -o "$TUN_NAME" -m length --length 0:256 -j TOS --set-tos Minimize-Delay 2>/dev/null || true

    if [[ "$REAL_IP" == "1" ]]; then
      iptables -w -t mangle -A PREROUTING -i "$TUN_NAME" -j CONNMARK --set-mark "$rt_table"
      iptables -w -t mangle -A OUTPUT -m connmark --mark "$rt_table" -j CONNMARK --restore-mark
      ip rule add fwmark "$rt_table" table "$rt_table"
      ip route replace default dev "$TUN_NAME" table "$rt_table"
    fi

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

  if [[ -f "$FAILOVER_CONF" ]]; then
    sed -i 's|^FAILOVER_ACTIVE=.*|FAILOVER_ACTIVE="0"|' "$FAILOVER_CONF" 2>/dev/null || true
  fi
}

measure_tunnel_loss() {
  local dev="$1"
  local peer_ip="$2"
  if ! ip link show "$dev" >/dev/null 2>&1; then
    echo "100"
    return
  fi
  local loss
  loss=$(ping -I "$dev" -c 5 -i 0.2 -W 1 "$peer_ip" 2>/dev/null | awk -F',' '/packet loss/ {gsub(/[^0-9]/,"",$3); print $3}')
  echo "${loss:-100}"
}

watchdog_loop() {
  local healthy_streak=0
  while true; do
    shopt -s nullglob
    local files=("$CONFIG_DIR"/tun_*.conf)
    shopt -u nullglob

    for conf in "${files[@]}"; do
      local TUN_ID="" TUN_NAME="" LOCATION="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" REAL_IP=""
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
      elif [[ "$LOCATION" == "1" && "${REAL_IP:-0}" == "2" ]]; then
        local safe_tag="${TUN_NAME//[^a-zA-Z0-9_-]/_}"
        if ! systemctl is-active --quiet "neco-haproxy-${safe_tag}.service" 2>/dev/null; then
          systemctl restart "neco-haproxy-${safe_tag}.service" >/dev/null 2>&1
        fi
      fi
    done

    # Smart Failover logic (runs on IRAN server when configured)
    if [[ -f "$FAILOVER_CONF" ]]; then
      local FAILOVER_ENABLED="0" PRIMARY_ID="" BACKUP_ID="" FAILOVER_ACTIVE="0"
      # shellcheck disable=SC1090
      source "$FAILOVER_CONF"

      if [[ "$FAILOVER_ENABLED" == "1" && -n "$PRIMARY_ID" && -n "$BACKUP_ID" ]]; then
        local p_conf="$CONFIG_DIR/tun_${PRIMARY_ID}.conf"
        local b_conf="$CONFIG_DIR/tun_${BACKUP_ID}.conf"

        if [[ -f "$p_conf" && -f "$b_conf" ]]; then
          local p_loc="" p_peer="" p_ports="" p_name="" p_mode="0"
          local b_peer="" b_name="" b_mode="0"
          p_loc=$(grep -E '^LOCATION=' "$p_conf" | cut -d'"' -f2)
          p_peer=$(grep -E '^IP_LOCAL_FOREIGN=' "$p_conf" | cut -d'"' -f2)
          p_ports=$(grep -E '^PORTS=' "$p_conf" | cut -d'"' -f2)
          p_name=$(grep -E '^TUN_NAME=' "$p_conf" | cut -d'"' -f2)
          p_mode=$(grep -E '^REAL_IP=' "$p_conf" | cut -d'"' -f2)
          p_mode="${p_mode:-0}"

          b_peer=$(grep -E '^IP_LOCAL_FOREIGN=' "$b_conf" | cut -d'"' -f2)
          b_name=$(grep -E '^TUN_NAME=' "$b_conf" | cut -d'"' -f2)
          b_mode=$(grep -E '^REAL_IP=' "$b_conf" | cut -d'"' -f2)
          b_mode="${b_mode:-0}"

          if [[ "$p_loc" == "1" && -n "$p_ports" ]]; then
            local p_loss b_loss
            p_loss=$(measure_tunnel_loss "$p_name" "$p_peer")

            if [[ "$FAILOVER_ACTIVE" == "0" ]]; then
              if (( p_loss >= 40 )); then
                b_loss=$(measure_tunnel_loss "$b_name" "$b_peer")
                if (( b_loss < 40 )); then
                  clear_nat_tag "$p_name"
                  clear_nat_tag "${b_name}-FO"
                  apply_port_rules "${b_name}-FO" "$b_peer" "$p_ports" "$b_mode"
                  sed -i 's|^FAILOVER_ACTIVE=.*|FAILOVER_ACTIVE="1"|' "$FAILOVER_CONF"
                  healthy_streak=0
                  echo "[$(date '+%Y-%m-%d %H:%M:%S')] [SMART FAILOVER] $p_name degraded (loss: ${p_loss}%). Switched ports ($p_ports) -> $b_name!" >> "$WATCHDOG_LOG"
                fi
              fi
            else
              if (( p_loss <= 10 )); then
                ((healthy_streak++))
                if (( healthy_streak >= 2 )); then
                  clear_nat_tag "${b_name}-FO"
                  clear_nat_tag "$p_name"
                  apply_port_rules "$p_name" "$p_peer" "$p_ports" "$p_mode"
                  sed -i 's|^FAILOVER_ACTIVE=.*|FAILOVER_ACTIVE="0"|' "$FAILOVER_CONF"
                  healthy_streak=0
                  echo "[$(date '+%Y-%m-%d %H:%M:%S')] [SMART FAILBACK] $p_name recovered (loss: ${p_loss}%). Restored ports ($p_ports) -> $p_name!" >> "$WATCHDOG_LOG"
                fi
              else
                healthy_streak=0
              fi
            fi
          fi
        fi
      fi
    fi

    sleep 30
  done
}

configure_smart_failover() {
  if [[ "$(detect_server_role)" != "1" ]]; then
    echo -e "${YELLOW}[!] Smart Failover فقط روی سرور ایران (IRAN) که فوروارد پورت انجام می‌دهد کاربرد دارد.${RESET}"
    return
  fi

  list_tunnels || return
  echo -e "\n${CYAN}--- تنظیم سوئیچ خودکار تانل پشتیبان (Smart Failover) ---${RESET}"
  echo "اگر تانل اصلی دچار قطعی یا پکت‌لاس بالای ۴۰٪ شود، پورت‌های آن به‌صورت خودکار روی تانل پشتیبان منتقل می‌شوند"
  echo "و پس از پایداری مجدد تانل اصلی، دوباره به مسیر اول برمی‌گردند."
  echo ""
  read -r -p "شماره تانل اصلی (Primary Tunnel ID) را وارد کنید: " P_ID
  read -r -p "شماره تانل پشتیبان (Backup Tunnel ID) را وارد کنید: " B_ID

  if [[ "$P_ID" == "$B_ID" || ! -f "$CONFIG_DIR/tun_${P_ID}.conf" || ! -f "$CONFIG_DIR/tun_${B_ID}.conf" ]]; then
    echo -e "${RED}[!] شماره تانل‌ها نامعتبر یا تکراری است. هر دو تانل باید از قبل ساخته شده باشند.${RESET}"
    return
  fi

  cat <<EOF > "$FAILOVER_CONF"
FAILOVER_ENABLED="1"
PRIMARY_ID="$P_ID"
BACKUP_ID="$B_ID"
FAILOVER_ACTIVE="0"
EOF
  echo -e "${GREEN}[+] Smart Failover فعال شد: NECO-${P_ID} (اصلی) -> NECO-${B_ID} (پشتیبان)${RESET}"
}

manage_watchdog() {
  local status_txt fo_txt="غیرفعال"
  if systemctl is-active --quiet neco-watchdog.service 2>/dev/null; then
    status_txt="${GREEN}فعال (ACTIVE - چک هر ۳۰ ثانیه)${RESET}"
  else
    status_txt="${RED}غیرفعال (INACTIVE)${RESET}"
  fi

  if [[ -f "$FAILOVER_CONF" ]]; then
    local FAILOVER_ENABLED="0" PRIMARY_ID="" BACKUP_ID="" FAILOVER_ACTIVE="0"
    # shellcheck disable=SC1090
    source "$FAILOVER_CONF"
    if [[ "$FAILOVER_ENABLED" == "1" ]]; then
      if [[ "$FAILOVER_ACTIVE" == "1" ]]; then
        fo_txt="${YELLOW}فعال (در حال حاضر روی تانل پشتیبان NECO-${BACKUP_ID})${RESET}"
      else
        fo_txt="${GREEN}فعال (NECO-${PRIMARY_ID} -> پشتیبان NECO-${BACKUP_ID})${RESET}"
      fi
    fi
  fi

  echo -e "\n${CYAN}--- نگهبان خودکار اتصال و Failover هوشمند (Auto-Heal Watchdog) ---${RESET}"
  echo -e "وضعیت Watchdog:       $status_txt"
  echo -e "وضعیت Smart Failover: $fo_txt"
  echo "-------------------------------------------------------------------"
  echo "1 - فعال‌سازی و دائمی کردن Watchdog"
  echo "2 - غیرفعال‌سازی Watchdog"
  echo "3 - تنظیم سوئیچ خودکار تانل پشتیبان (Smart Failover)"
  echo "4 - غیرفعال‌سازی Smart Failover"
  echo "5 - مشاهده گزارش قطعی‌ها و سوئیچ‌ها (Log)"
  echo "0 - بازگشت"
  read -r -p "یک گزینه را انتخاب کنید: " WD_CHOICE

  case "$WD_CHOICE" in
    1)
      cat <<EOF > "$WATCHDOG_SERVICE"
[Unit]
Description=NECO GRE Auto-Heal & Failover Watchdog
After=network-online.target neco-gre.service

[Service]
Type=simple
ExecStart=$BIN_PATH --watchdog
Restart=always
RestartSec=5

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
      configure_smart_failover
      if ! systemctl is-active --quiet neco-watchdog.service 2>/dev/null; then
        echo -e "${YELLOW}[*] نکته: برای عملکرد Smart Failover، گزینه ۱ (فعال‌سازی Watchdog) را هم بزنید.${RESET}"
      fi
      ;;
    4)
      rm -f "$FAILOVER_CONF"
      echo -e "${YELLOW}[*] Smart Failover غیرفعال شد.${RESET}"
      ;;
    5)
      if [[ -f "$WATCHDOG_LOG" ]]; then
        echo -e "\n${CYAN}--- آخرین ۲۰ رویداد Watchdog و Failover ---${RESET}"
        tail -n 20 "$WATCHDOG_LOG"
      else
        echo -e "${YELLOW}هنوز هیچ قطعی یا سوئیچی ثبت نشده است.${RESET}"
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

print_peer_sync_command() {
  local conf="$1"
  local TUN_ID="" TUN_NAME="" LOCATION="" IP_IRAN="" IP_FOREIGN="" MTU="" REAL_IP=""
  # shellcheck disable=SC1090
  source "$conf"
  MTU="${MTU:-$DEFAULT_MTU}"
  REAL_IP="${REAL_IP:-0}"

  local peer_loc="2" peer_label="FOREIGN (خارج)"
  if [[ "$LOCATION" == "2" ]]; then
    peer_loc="1"
    peer_label="IRAN (ایران)"
  fi

  local sync_cmd="curl -fsSL --connect-timeout 10 --max-time 30 \"${REPO_RAW_URL}?t=\$(date +%s)\" -o /tmp/neco-gre.new && grep -q \"END OF NECO-GRE\" /tmp/neco-gre.new && mv /tmp/neco-gre.new /usr/local/bin/neco-gre && chmod +x /usr/local/bin/neco-gre && sudo neco-gre --quick-add --id ${TUN_ID} --loc ${peer_loc} --iran ${IP_IRAN} --foreign ${IP_FOREIGN} --mtu ${MTU} --mode ${REAL_IP}"

  echo -e "\n${CYAN}================ دستور نصب و تانل خودکار برای سرور ${peer_label} ================${RESET}"
  echo -e "${YELLOW}این دستور تک‌خطی را کپی کرده و در ترمینال سرور مقابل پیست (Paste) کنید تا اسکریپت نصب و تانل متصل شود:${RESET}\n"
  echo -e "${GREEN}${sync_cmd}${RESET}"
  echo -e "\n${CYAN}===================================================================================${RESET}"
}

show_peer_sync_menu() {
  list_tunnels || return
  echo ""
  read -r -p "Enter Tunnel ID to generate One-Click Peer Sync command: " TUN_ID
  local conf="$CONFIG_DIR/tun_${TUN_ID}.conf"

  if [[ ! -f "$conf" ]]; then
    echo -e "${RED}[!] Tunnel ID $TUN_ID not found.${RESET}"
    return
  fi

  print_peer_sync_command "$conf"
}

quick_add_tunnel() {
  local TUN_ID="" LOCATION="" IP_IRAN="" IP_FOREIGN="" MTU="$DEFAULT_MTU" REAL_IP="0" PORTS=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --id) TUN_ID="$2"; shift 2 ;;
      --loc) LOCATION="$2"; shift 2 ;;
      --iran) IP_IRAN="$2"; shift 2 ;;
      --foreign) IP_FOREIGN="$2"; shift 2 ;;
      --mtu) MTU="$2"; shift 2 ;;
      --mode) REAL_IP="$2"; shift 2 ;;
      --ports) PORTS="$2"; shift 2 ;;
      *) shift ;;
    esac
  done

  if ! [[ "$TUN_ID" =~ ^[0-9]+$ ]] || (( TUN_ID < 1 || TUN_ID > 250 )); then
    echo -e "${RED}[!] Invalid Tunnel ID in quick-add command.${RESET}"
    return 1
  fi

  if [[ "$LOCATION" != "1" && "$LOCATION" != "2" ]]; then
    echo -e "${RED}[!] Invalid location in quick-add command.${RESET}"
    return 1
  fi

  if [[ -z "$IP_IRAN" || -z "$IP_FOREIGN" ]]; then
    echo -e "${RED}[!] Missing IRAN or FOREIGN IP in quick-add command.${RESET}"
    return 1
  fi

  if ! [[ "$MTU" =~ ^[0-9]+$ ]] || (( MTU < 1280 || MTU > 1472 )); then
    MTU="$DEFAULT_MTU"
  fi

  if [[ "$REAL_IP" != "0" && "$REAL_IP" != "1" && "$REAL_IP" != "2" ]]; then
    REAL_IP="0"
  fi

  if [[ "$LOCATION" == "1" && -z "$PORTS" ]]; then
    echo -e "${YELLOW}Tip: Enter standard ports (443,8443,2000:3000) or mapped ports (9091>443)${RESET}"
    read -r -p "Enter ports to forward on IRAN: " PORTS
    PORTS="${PORTS// /}"
    PORTS="${PORTS//-/:}"
    if [[ -z "$PORTS" ]]; then
      echo -e "${RED}[!] Ports cannot be empty for IRAN server.${RESET}"
      return 1
    fi
  fi

  cleanup_legacy_artifacts
  self_install

  local conf="$CONFIG_DIR/tun_${TUN_ID}.conf"
  if [[ -f "$conf" ]]; then
    echo -e "${YELLOW}[*] Updating existing NECO-${TUN_ID} configuration...${RESET}"
    remove_tunnel_runtime "$conf"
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
REAL_IP="$REAL_IP"
EOF

  if apply_tunnel "$conf"; then
    setup_systemd
    local mode_txt="SNAT"
    [[ "$REAL_IP" == "1" ]] && mode_txt="REAL-IP"
    [[ "$REAL_IP" == "2" ]] && mode_txt="PROXY-PROTO"

    echo -e "\n${GREEN}[+] One-Click Sync Complete! Tunnel $TUN_NAME [${mode_txt}] is active & saved permanently!${RESET}"
    local peer_tun_ip
    if [[ "$LOCATION" == "1" ]]; then
      peer_tun_ip="$IP_LOCAL_FOREIGN"
      echo -e "${YELLOW}    Role: IRAN | Local: $IP_LOCAL_IRAN <-> Remote: $IP_LOCAL_FOREIGN | MTU: $MTU | Ports: $PORTS${RESET}"
    else
      peer_tun_ip="$IP_LOCAL_IRAN"
      echo -e "${YELLOW}    Role: FOREIGN | Local: $IP_LOCAL_FOREIGN <-> Remote: $IP_LOCAL_IRAN | MTU: $MTU${RESET}"
    fi

    echo -e "${YELLOW}[*] Verifying tunnel connectivity ($peer_tun_ip)...${RESET}"
    if ping -I "$TUN_NAME" -c 3 -W 2 "$peer_tun_ip" >/dev/null 2>&1; then
      echo -e "${GREEN}[+] Tunnel $TUN_NAME is UP and reachable! Both servers are now synced.${RESET}"
    else
      echo -e "${YELLOW}[!] Tunnel created, waiting for peer server ($peer_tun_ip) to come online.${RESET}"
    fi
    return 0
  else
    remove_tunnel_runtime "$conf"
    rm -f "$conf"
    echo -e "${RED}[!] Failed to create tunnel $TUN_NAME.${RESET}"
    return 1
  fi
}

add_tunnel() {
  echo -e "\n${CYAN}--- Add New NECO GRE Tunnel ---${RESET}"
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
    echo -e "${YELLOW}Tip: Enter standard ports (443,8443,2000:3000) or mapped ports (9091>443)${RESET}"
    read -r -p "Enter ports to forward: " PORTS
    PORTS="${PORTS// /}"
    PORTS="${PORTS//-/:}"
    if [[ -z "$PORTS" ]]; then
      echo -e "${RED}[!] Ports cannot be empty for IRAN server.${RESET}"
      return
    fi
  fi

  echo -e "\nSelect IP Forwarding Mode:"
  echo -e "1 - ${YELLOW}SNAT Mode (Default)${RESET}              -> استاندارد و مخفی (آی‌پی تانل به خارج می‌رسد)"
  echo -e "2 - ${GREEN}Proxy-Protocol Mode (Recommended)${RESET} -> تانل مخفی SNAT + ارسال آی‌پی واقعی به 3x-ui (نیاز به روشن کردن Accept Proxy Protocol)"
  echo -e "3 - ${CYAN}Real-IP Mode (Raw Kernel)${RESET}       -> انتقال مستقیم آی‌پی کاربر در هدر تانل (نیاز به تنظیم در هر دو سرور)"
  read -r -p "Enter mode (1-3) [Default: 1]: " MODE_CHOICE
  MODE_CHOICE="${MODE_CHOICE:-1}"

  local REAL_IP="0"
  if [[ "$MODE_CHOICE" == "2" ]]; then
    REAL_IP="2"
  elif [[ "$MODE_CHOICE" == "3" ]]; then
    REAL_IP="1"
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
REAL_IP="$REAL_IP"
EOF

  if apply_tunnel "$conf"; then
    setup_systemd
    local mode_txt="SNAT"
    [[ "$REAL_IP" == "1" ]] && mode_txt="REAL-IP"
    [[ "$REAL_IP" == "2" ]] && mode_txt="PROXY-PROTO (Stealth SNAT + 3x-ui IP Limit)"
    echo -e "${GREEN}[+] Tunnel $TUN_NAME created [${mode_txt}] with full Kernel optimizations!${RESET}"
    if [[ "$LOCATION" == "1" ]]; then
      echo -e "${YELLOW}    Local: $IP_LOCAL_IRAN <-> Remote: $IP_LOCAL_FOREIGN | MTU: $MTU | Ports: $PORTS${RESET}"
    else
      echo -e "${YELLOW}    Local: $IP_LOCAL_FOREIGN <-> Remote: $IP_LOCAL_IRAN | MTU: $MTU${RESET}"
    fi
    print_peer_sync_command "$conf"
  else
    remove_tunnel_runtime "$conf"
    rm -f "$conf"
    echo -e "${RED}[!] Failed to create tunnel $TUN_NAME. Check IPs or kernel ip_gre module.${RESET}"
  fi
}

list_tunnels() {
  echo -e "\n${CYAN}--- Saved NECO GRE Tunnels ---${RESET}"
  shopt -s nullglob
  local files=("$CONFIG_DIR"/tun_*.conf)
  shopt -u nullglob

  if [[ ${#files[@]} -eq 0 ]]; then
    echo -e "${YELLOW}No tunnels configured yet.${RESET}"
    return 1
  fi

  printf "%-4s %-9s %-8s %-12s %-16s %-13s %-5s %-15s %-14s %-6s\n" "ID" "NAME" "ROLE" "MODE" "PEER IP" "LOCAL TUN" "MTU" "PORTS" "TRAFFIC" "STATUS"
  echo "-------------------------------------------------------------------------------------------------------------------"

  for conf in "${files[@]}"; do
    local TUN_ID="" TUN_NAME="" LOCATION="" IP_IRAN="" IP_FOREIGN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" PORTS="" MTU="" REAL_IP=""
    # shellcheck disable=SC1090
    source "$conf"
    MTU="${MTU:-$DEFAULT_MTU}"
    REAL_IP="${REAL_IP:-0}"

    local role peer_ip local_tun ports_disp status traffic_disp mode_disp
    if [[ "$REAL_IP" == "2" ]]; then
      mode_disp="PROXY-PROTO"
    elif [[ "$REAL_IP" == "1" ]]; then
      mode_disp="REAL-IP"
    else
      mode_disp="SNAT"
    fi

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

    printf "%-4s %-9s %-8s %-12s %-16s %-13s %-5s %-15s %-14s %b\n" "$TUN_ID" "$TUN_NAME" "$role" "$mode_disp" "$peer_ip" "$local_tun" "$MTU" "$ports_disp" "$traffic_disp" "$status"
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
  read -r -p "Enter NEW MTU (1280-1472, e.g. 1360 or 1400 or 1440): " NEW_MTU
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
    print_peer_sync_command "$conf"
  else
    echo -e "${RED}[!] Failed to reapply tunnel $TUN_NAME.${RESET}"
  fi
}

change_tunnel_mode() {
  list_tunnels || return
  echo ""
  read -r -p "Enter Tunnel ID to change forwarding mode: " TUN_ID
  local conf="$CONFIG_DIR/tun_${TUN_ID}.conf"

  if [[ ! -f "$conf" ]]; then
    echo -e "${RED}[!] Tunnel ID $TUN_ID not found.${RESET}"
    return
  fi

  local TUN_NAME="" LOCATION=""
  # shellcheck disable=SC1090
  source "$conf"

  echo -e "\nSelect New Mode for ${CYAN}$TUN_NAME${RESET}:"
  echo -e "1 - ${YELLOW}SNAT Mode${RESET}              -> استاندارد و مخفی (بدون ارسال آی‌پی کاربر)"
  echo -e "2 - ${GREEN}Proxy-Protocol Mode${RESET}    -> تانل مخفی SNAT + ارسال آی‌پی واقعی به 3x-ui (پیشنهادی برای IP Limit)"
  echo -e "3 - ${CYAN}Real-IP Mode${RESET}           -> انتقال مستقیم آی‌پی کاربر در هدر تانل"
  read -r -p "Enter choice (1-3): " M_CHOICE

  local new_mode="" mode_label=""
  case "$M_CHOICE" in
    1) new_mode="0"; mode_label="SNAT Mode" ;;
    2) new_mode="2"; mode_label="Proxy-Protocol Mode" ;;
    3) new_mode="1"; mode_label="Real-IP Mode" ;;
    *) echo -e "${RED}[!] Invalid choice.${RESET}"; return ;;
  esac

  remove_tunnel_runtime "$conf"
  if grep -q '^REAL_IP=' "$conf"; then
    sed -i "s|^REAL_IP=.*|REAL_IP=\"$new_mode\"|" "$conf"
  else
    echo "REAL_IP=\"$new_mode\"" >> "$conf"
  fi

  if apply_tunnel "$conf"; then
    echo -e "${GREEN}[+] $TUN_NAME updated to ${mode_label}!${RESET}"
    if [[ "$new_mode" == "2" ]]; then
      echo -e "${YELLOW}[*] یادآوری: در پنل 3x-ui سرور خارج، وارد تنظیمات اینباند شوید و گزینه Accept Proxy Protocol را فعال کنید.${RESET}"
    elif [[ "$new_mode" == "1" ]]; then
      print_peer_sync_command "$conf"
    fi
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
  echo -e "${GREEN}[+] Tunnel NECO-${TUN_ID} and its rules were removed permanently.${RESET}"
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
  if ping -I "$TUN_NAME" -c 4 -W 2 "$target_ip"; then
    echo -e "${GREEN}[+] Tunnel $TUN_NAME is reachable and healthy!${RESET}"
  else
    echo -e "${RED}[!] Ping failed. Check that NECO-${TUN_ID} is set up on the peer server.${RESET}"
  fi
}

check_status() {
  local raw_notrack="OFF" wd_status="OFF" fo_status="OFF" wan_dev nic_info="N/A" cpu_gov="N/A"
  iptables -w -t raw -C PREROUTING -p gre -j NOTRACK 2>/dev/null && raw_notrack="ON"
  systemctl is-active --quiet neco-watchdog.service 2>/dev/null && wd_status="ON (30s)"

  if [[ -f "$FAILOVER_CONF" ]]; then
    local FAILOVER_ENABLED="0" PRIMARY_ID="" BACKUP_ID=""
    # shellcheck disable=SC1090
    source "$FAILOVER_CONF"
    [[ "$FAILOVER_ENABLED" == "1" ]] && fo_status="ON (NECO-${PRIMARY_ID} -> NECO-${BACKUP_ID})"
  fi

  if [[ -r /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor ]]; then
    cpu_gov=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null)
  else
    cpu_gov="hypervisor-managed"
  fi

  wan_dev=$(get_primary_iface)
  if [[ -n "$wan_dev" ]]; then
    local wan_qdisc
    wan_qdisc=$(tc qdisc show dev "$wan_dev" 2>/dev/null | awk 'NR==1{print $2}')
    if command -v ethtool >/dev/null 2>&1; then
      local gro_s gso_s
      gro_s=$(ethtool -k "$wan_dev" 2>/dev/null | awk '/generic-receive-offload:/ {print $2}')
      gso_s=$(ethtool -k "$wan_dev" 2>/dev/null | awk '/generic-segmentation-offload:/ {print $2}')
      nic_info="${wan_dev} (Qdisc: ${wan_qdisc:-n/a}, GRO: ${gro_s:-n/a}, GSO: ${gso_s:-n/a})"
    else
      nic_info="${wan_dev} (Qdisc: ${wan_qdisc:-n/a}, RPS/XPS active)"
    fi
  fi

  local ct_cur ct_max
  ct_cur=$(sysctl -n net.netfilter.nf_conntrack_count 2>/dev/null || echo "N/A")
  ct_max=$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null || echo "N/A")

  echo -e "\n${CYAN}--- Ultra-GRE Performance & Kernel Status ---${RESET}"
  echo -e "IP Forwarding:      ${GREEN}$(sysctl -n net.ipv4.ip_forward 2>/dev/null)${RESET}"
  echo -e "TCP Congestion:     ${GREEN}$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)${RESET}"
  echo -e "Default Qdisc:      ${GREEN}$(sysctl -n net.core.default_qdisc 2>/dev/null)${RESET}"
  echo -e "Idle Slow-Start:    ${GREEN}OFF (tcp_slow_start_after_idle=0)${RESET}"
  echo -e "Low-Latency Queue:  ${GREEN}ON (notsent_lowat=16KB, mtu_probing=1)${RESET}"
  echo -e "CPU Cores / Gov:    ${GREEN}$(nproc) cores (${cpu_gov}, RPS/XPS: $(get_cpu_mask))${RESET}"
  echo -e "Netdev Backlog:     ${GREEN}$(sysctl -n net.core.netdev_max_backlog 2>/dev/null) pkts (budget: $(sysctl -n net.core.netdev_budget 2>/dev/null))${RESET}"
  echo -e "Conntrack Table:    ${GREEN}${ct_cur} / ${ct_max} (30s cleanup, lo/GRE NOTRACK)${RESET}"
  echo -e "WAN NIC Tuning:     ${GREEN}${nic_info}${RESET}"
  echo -e "GRE Raw NOTRACK:    ${GREEN}${raw_notrack}${RESET}"
  echo -e "Gaming Packet QoS:  ${GREEN}ON (TOS 0x10 + tc prio + fq_codel)${RESET}"
  echo -e "Auto-Heal Watchdog: ${GREEN}${wd_status}${RESET}"
  echo -e "Smart Failover:     ${GREEN}${fo_status}${RESET}"
  echo -e "TCP Buffers:        ${YELLOW}Default OS ($(sysctl -n net.ipv4.tcp_wmem 2>/dev/null))${RESET}"
  echo ""
  echo -e "${CYAN}Active NECO GRE Interfaces:${RESET}"
  shopt -s nullglob
  local found=0
  for conf in "$CONFIG_DIR"/tun_*.conf; do
    local TUN_NAME="" REAL_IP=""
    # shellcheck disable=SC1090
    source "$conf"
    if ip link show "$TUN_NAME" >/dev/null 2>&1; then
      found=1
      local cur_mtu tx_q rps_val qdisc_root mode_badge="SNAT"
      [[ "${REAL_IP:-0}" == "1" ]] && mode_badge="REAL-IP"
      [[ "${REAL_IP:-0}" == "2" ]] && mode_badge="PROXY-PROTO"
      cur_mtu=$(ip -o link show "$TUN_NAME" | awk '{for(i=1;i<=NF;i++) if($i=="mtu") print $(i+1)}')
      tx_q=$(cat "/sys/class/net/${TUN_NAME}/tx_queue_len" 2>/dev/null || echo "N/A")
      rps_val=$(cat "/sys/class/net/${TUN_NAME}/queues/rx-0/rps_cpus" 2>/dev/null || echo "N/A")
      qdisc_root=$(tc qdisc show dev "$TUN_NAME" 2>/dev/null | awk 'NR==1{print $2}')
      echo -e "  ${YELLOW}${TUN_NAME}${RESET} [${GREEN}${mode_badge}${RESET}] -> MTU: ${GREEN}${cur_mtu}${RESET} | TXQ: ${GREEN}${tx_q}${RESET} | Qdisc: ${GREEN}${qdisc_root:-noqueue}${RESET} | RPS/XPS: ${GREEN}${rps_val}${RESET}"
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
elif [[ "$1" == "--quick-add" ]]; then
  shift
  quick_add_tunnel "$@"
  exit $?
fi

cleanup_legacy_artifacts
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
  echo "1  - Add New Tunnel (SNAT / Proxy-Protocol / Real-IP)"
  echo "2  - List Tunnels, Mode, Traffic & Status"
  echo "3  - Edit Tunnel Ports (IRAN)"
  echo "4  - Edit Tunnel MTU (Auto-MSS)"
  echo -e "5  - ${CYAN}Change Forwarding Mode (SNAT / Proxy-Protocol / Real-IP)${RESET}"
  echo -e "6  - ${GREEN}Get One-Click Peer Sync Command (دستور نصب و تانل خودکار سرور مقابل)${RESET}"
  echo "7  - Bulk Update Server IP (IRAN / FOREIGN)"
  echo "8  - Test Saved Tunnel Connection"
  echo "9  - Restart / Reapply All Tunnels"
  echo -e "10 - Switch CUBIC / BBR ${YELLOW}[Active: ${ACTIVE_CC}]${RESET}"
  echo "11 - Watchdog & Smart Failover (نگهبان خودکار و سوئیچ پشتیبان)"
  echo "12 - Check Performance & Kernel Status"
  echo "13 - Delete a Tunnel"
  echo "99 - Exit"
  echo ""
  read -r -p "Select an option: " CHOICE

  case "$CHOICE" in
    0) pre_tunnel_test ;;
    1) add_tunnel ;;
    2) list_tunnels ;;
    3) edit_ports ;;
    4) edit_mtu ;;
    5) change_tunnel_mode ;;
    6) show_peer_sync_menu ;;
    7) bulk_update_ip ;;
    8) test_tunnel ;;
    9) restore_all && echo -e "${GREEN}[+] All saved tunnels reapplied with full kernel optimizations.${RESET}" ;;
    10) select_congestion_control ;;
    11) manage_watchdog ;;
    12) check_status ;;
    13) delete_tunnel ;;
    99) exit 0 ;;
    *) echo -e "${RED}[!] Invalid option.${RESET}" ;;
  esac
  echo ""
  read -r -p "Press Enter to continue..." _
done
# END OF NECO-GRE

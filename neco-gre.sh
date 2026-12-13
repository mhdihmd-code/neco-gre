#!/bin/bash

CYAN='\033[0;36m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
RESET='\033[0m'

CONFIG_DIR="/etc/neco-gre"
CC_CONF="$CONFIG_DIR/cc.conf"
FAILOVER_CONF="$CONFIG_DIR/failover.conf"
SPLIT_CONF="$CONFIG_DIR/split.conf"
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
  for svc_file in /etc/systemd/system/neco-tcp-*.service /etc/systemd/system/neco-mux-*.service /etc/systemd/system/neco-haproxy-*.service; do
    local sname
    sname=$(basename "$svc_file")
    systemctl stop "$sname" 2>/dev/null || true
    systemctl disable "$sname" 2>/dev/null || true
    rm -f "$svc_file"
  done
  shopt -u nullglob
  rm -f /usr/local/bin/neco-tcp /usr/local/bin/neco-backhaul "$CONFIG_DIR"/tcp_*.toml "$CONFIG_DIR"/mux_*.toml "$CONFIG_DIR"/haproxy_*.cfg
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

get_tunnel_ifaces() {
  local tid="$1"
  local lanes="${2:-1}"
  echo "NECO-${tid}"
  if (( lanes > 1 )); then
    local l
    for (( l=2; l<=lanes; l++ )); do
      echo "NECO-${tid}-L${l}"
    done
  fi
}

get_lane_dev() {
  local tid="$1"
  local lane="$2"
  if (( lane == 1 )); then
    echo "NECO-${tid}"
  else
    echo "NECO-${tid}-L${lane}"
  fi
}

get_lane_foreign_ip() {
  local tid="$1"
  local lane="$2"
  if (( lane == 1 )); then
    echo "10.10.${tid}.1"
  else
    local offset=$(((lane - 2) * 4))
    echo "10.11.${tid}.$((offset + 1))"
  fi
}

get_lane_iran_ip() {
  local tid="$1"
  local lane="$2"
  if (( lane == 1 )); then
    echo "10.10.${tid}.2"
  else
    local offset=$(((lane - 2) * 4))
    echo "10.11.${tid}.$((offset + 2))"
  fi
}

get_lane_subnet() {
  local tid="$1"
  local lane="$2"
  if (( lane == 1 )); then
    echo "10.10.${tid}.0/30"
  else
    local offset=$(((lane - 2) * 4))
    echo "10.11.${tid}.${offset}/30"
  fi
}

get_tunnel_target_ip() {
  local tid="$1"
  local lanes="${2:-1}"
  if (( lanes > 1 )); then
    echo "10.12.${tid}.1"
  else
    echo "10.10.${tid}.1"
  fi
}

get_tunnel_snat_ip() {
  local tid="$1"
  local lanes="${2:-1}"
  if (( lanes > 1 )); then
    echo "10.12.${tid}.2"
  else
    echo "10.10.${tid}.2"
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
  local wan_dev mask
  wan_dev=$(get_primary_iface)
  mask=$(get_cpu_mask)

  if [[ -n "$wan_dev" ]]; then
    apply_rps_xps "$wan_dev"
    tc qdisc replace dev "$wan_dev" root "$target_qdisc" 2>/dev/null || true

    awk -v dev="$wan_dev" '$0 ~ dev {gsub(":", "", $1); print $1}' /proc/interrupts 2>/dev/null | while read -r irq; do
      if [[ -w "/proc/irq/${irq}/smp_affinity" ]]; then
        echo "$mask" > "/proc/irq/${irq}/smp_affinity" 2>/dev/null || true
      fi
    done

    if command -v ethtool >/dev/null 2>&1; then
      ethtool -K "$wan_dev" gro on gso on 2>/dev/null || true
      ethtool -K "$wan_dev" lro off 2>/dev/null || true

      local max_rx max_tx
      max_rx=$(ethtool -g "$wan_dev" 2>/dev/null | awk '/Pre-set maximums:/{f=1;next} /Current hardware settings:/{f=0} f && /^RX:/{print $2; exit}')
      max_tx=$(ethtool -g "$wan_dev" 2>/dev/null | awk '/Pre-set maximums:/{f=1;next} /Current hardware settings:/{f=0} f && /^TX:/{print $2; exit}')
      [[ "$max_rx" =~ ^[0-9]+$ ]] && (( max_rx > 0 )) && ethtool -G "$wan_dev" rx "$max_rx" 2>/dev/null || true
      [[ "$max_tx" =~ ^[0-9]+$ ]] && (( max_tx > 0 )) && ethtool -G "$wan_dev" tx "$max_tx" 2>/dev/null || true

      ethtool -C "$wan_dev" adaptive-rx off rx-usecs 10 tx-usecs 10 2>/dev/null || \
        ethtool -C "$wan_dev" rx-usecs 10 2>/dev/null || true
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
    tc qdisc add dev "$dev" parent 1:1 handle 10: fq_codel target 3ms interval 40ms quantum 300 2>/dev/null || \
      tc qdisc add dev "$dev" parent 1:1 handle 10: fq_codel 2>/dev/null || true
    tc qdisc add dev "$dev" parent 1:2 handle 20: fq_codel target 3ms interval 40ms quantum 300 2>/dev/null || \
      tc qdisc add dev "$dev" parent 1:2 handle 20: fq_codel 2>/dev/null || true
    tc qdisc add dev "$dev" parent 1:3 handle 30: fq_codel target 3ms interval 40ms quantum 300 2>/dev/null || \
      tc qdisc add dev "$dev" parent 1:3 handle 30: fq_codel 2>/dev/null || true

    # Prioritize TCP SYN/ACK/control packets (<=127B) without modifying outer TOS/DSCP
    tc filter add dev "$dev" protocol ip parent 1:0 prio 1 u32 match ip protocol 6 0xff match u16 0x0000 0xff80 at 2 flowid 1:1 2>/dev/null || true
    # Prioritize DNS queries/responses (UDP 53) & small UDP packets (<=127B)
    tc filter add dev "$dev" protocol ip parent 1:0 prio 2 u32 match ip protocol 17 0xff match ip dport 53 0xffff flowid 1:1 2>/dev/null || true
    tc filter add dev "$dev" protocol ip parent 1:0 prio 2 u32 match ip protocol 17 0xff match ip sport 53 0xffff flowid 1:1 2>/dev/null || true
    tc filter add dev "$dev" protocol ip parent 1:0 prio 3 u32 match ip protocol 17 0xff match u16 0x0000 0xff80 at 2 flowid 1:1 2>/dev/null || true
  fi
}

setup_flowtable_offload() {
  nft delete table inet neco_fastpath 2>/dev/null || true

  [[ "$(detect_server_role)" != "1" ]] && return 0
  command -v nft >/dev/null 2>&1 || return 0

  local wan_dev
  wan_dev=$(get_primary_iface)
  [[ -z "$wan_dev" ]] && return 0

  local devs=("$wan_dev")
  shopt -s nullglob
  for net_dev in /sys/class/net/NECO*; do
    local dname
    dname=$(basename "$net_dev")
    [[ "$dname" == "NECO-TEST" ]] && continue
    devs+=("$dname")
  done
  shopt -u nullglob

  (( ${#devs[@]} < 2 )) && return 0

  modprobe nf_flow_table 2>/dev/null || true
  modprobe nf_flow_table_inet 2>/dev/null || true

  local dev_list
  dev_list=$(printf "%s, " "${devs[@]}")
  dev_list="${dev_list%, }"

  nft -f - <<EOF 2>/dev/null || true
table inet neco_fastpath {
    flowtable ft_neco {
        hook ingress priority 0;
        devices = { ${dev_list} };
    }
    chain forward {
        type filter hook forward priority filter; policy accept;
        iifname "NECO*" ip protocol { tcp, udp } ct state established flow add @ft_neco
        oifname "NECO*" ip protocol { tcp, udp } ct state established flow add @ft_neco
    }
}
EOF
}

create_gre_iface() {
  local dev="$1"
  local local_ip="$2"
  local remote_ip="$3"
  local key="$4"
  local mtu="$5"

  ip link add name "$dev" type gre local "$local_ip" remote "$remote_ip" ttl 255 key "$key" ignore-df 2>/dev/null || \
    ip link add name "$dev" type gre local "$local_ip" remote "$remote_ip" ttl 255 key "$key" || return 1

  ip link set "$dev" mtu "$mtu" txqueuelen 2000 up
  apply_rps_xps "$dev"
  apply_tunnel_qos_qdisc "$dev"
  sysctl -w "net.ipv4.conf.${dev}.rp_filter=0" >/dev/null 2>&1 || true
  return 0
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
net.ipv4.conf.lo.rp_filter = 0
net.ipv4.fib_multipath_hash_policy = 1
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
  sysctl -w net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0 net.ipv4.conf.lo.rp_filter=0 >/dev/null 2>&1 || true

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
    create_gre_iface "NECO-TEST" "$T_FOREIGN" "$T_IRAN" "9999" "$f_mtu"
    ip addr add 10.254.254.1/30 dev NECO-TEST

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
    create_gre_iface "NECO-TEST" "$T_IRAN" "$T_FOREIGN" "9999" "$active_test_mtu"
    ip addr add 10.254.254.2/30 dev NECO-TEST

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
  iptables-save -t nat 2>/dev/null | grep -E "^-A PREROUTING .*--comment \"?${tag}\"?([[:space:]]|$)" | sed 's/^-A /-D /' | while read -r rule; do
    # shellcheck disable=SC2086
    eval "iptables -w -t nat $rule" 2>/dev/null || true
  done
}

clear_ecmp_chain() {
  local tid="$1"
  local chain="NECO-ECMP-${tid}"
  iptables-save -t mangle 2>/dev/null | grep -E "^-A PREROUTING .*-j ${chain}([[:space:]]|$)" | sed 's/^-A /-D /' | while read -r rule; do
    # shellcheck disable=SC2086
    eval "iptables -w -t mangle $rule" 2>/dev/null || true
  done
  iptables-w -t mangle -F "$chain" 2>/dev/null || true
  iptables-w -t mangle -X "$chain" 2>/dev/null || true
}

setup_iran_ecmp_pinning() {
  local tid="$1"
  local lanes="$2"
  local ports_str="$3"

  clear_ecmp_chain "$tid"
  (( lanes <= 1 )) && return 0

  local chain="NECO-ECMP-${tid}"
  local base_mark=$((10000 + tid * 10))

  iptables -w -t mangle -C PREROUTING ! -i NECO+ -m connmark ! --mark 0 -j CONNMARK --restore-mark 2>/dev/null || \
    iptables -w -t mangle -I PREROUTING 1 ! -i NECO+ -m connmark ! --mark 0 -j CONNMARK --restore-mark

  iptables -w -t mangle -N "$chain"

  local l
  for (( l=1; l<lanes; l++ )); do
    local rem=$((lanes - l + 1))
    local mark=$((base_mark + l))
    iptables -w -t mangle -A "$chain" -m connmark --mark 0 -m statistic --mode nth --every "$rem" --packet 0 -j CONNMARK --set-mark "$mark"
  done
  iptables -w -t mangle -A "$chain" -m connmark --mark 0 -j CONNMARK --set-mark "$((base_mark + lanes))"
  iptables -w -t mangle -A "$chain" -j CONNMARK --restore-mark

  local plain_ports=()
  IFS=',' read -ra items <<< "$ports_str"
  for item in "${items[@]}"; do
    [[ -z "$item" ]] && continue
    if [[ "$item" == *">"* ]]; then
      local in_p="${item%%>*}"
      iptables -w -t mangle -A PREROUTING ! -i NECO+ -p tcp --dport "$in_p" -m conntrack --ctstate NEW -j "$chain"
      iptables -w -t mangle -A PREROUTING ! -i NECO+ -p udp --dport "$in_p" -m conntrack --ctstate NEW -j "$chain"
    else
      plain_ports+=("$item")
    fi
  done

  if [[ ${#plain_ports[@]} -gt 0 ]]; then
    local joined
    joined=$(IFS=','; echo "${plain_ports[*]}")
    iptables -w -t mangle -A PREROUTING ! -i NECO+ -p tcp -m multiport --dports "$joined" -m conntrack --ctstate NEW -j "$chain"
    iptables -w -t mangle -A PREROUTING ! -i NECO+ -p udp -m multiport --dports "$joined" -m conntrack --ctstate NEW -j "$chain"
  fi
}

apply_port_rules() {
  local comment_tag="$1"
  local target_ip="$2"
  local ports_str="$3"
  local proto_filter="${4:-all}"
  local plain_ports=()

  IFS=',' read -ra items <<< "$ports_str"
  for item in "${items[@]}"; do
    [[ -z "$item" ]] && continue
    if [[ "$item" == *">"* ]]; then
      local in_p="${item%%>*}"
      local out_p="${item##*>}"
      if [[ "$proto_filter" != "udp" ]]; then
        iptables -w -t nat -I PREROUTING 1 -p tcp --dport "$in_p" -m comment --comment "$comment_tag" -j DNAT --to-destination "${target_ip}:${out_p}"
      fi
      if [[ "$proto_filter" != "tcp" ]]; then
        iptables -w -t nat -I PREROUTING 1 -p udp --dport "$in_p" -m comment --comment "$comment_tag" -j DNAT --to-destination "${target_ip}:${out_p}"
      fi
    else
      plain_ports+=("$item")
    fi
  done

  if [[ ${#plain_ports[@]} -gt 0 ]]; then
    local joined
    joined=$(IFS=','; echo "${plain_ports[*]}")
    if [[ "$proto_filter" != "udp" ]]; then
      iptables -w -t nat -I PREROUTING 1 -p tcp -m multiport --dports "$joined" -m comment --comment "$comment_tag" -j DNAT --to-destination "$target_ip"
    fi
    if [[ "$proto_filter" != "tcp" ]]; then
      iptables -w -t nat -I PREROUTING 1 -p udp -m multiport --dports "$joined" -m comment --comment "$comment_tag" -j DNAT --to-destination "$target_ip"
    fi
  fi
  return 0
}

remove_tunnel_runtime() {
  local conf="$1"
  local TUN_ID="" TUN_NAME="" LOCATION="" IP_IRAN="" IP_FOREIGN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" PORTS="" MTU=""
  # shellcheck disable=SC1090
  source "$conf"
  MTU="${MTU:-$DEFAULT_MTU}"
  local mss=$((MTU - 40))
  local legacy_mss=$((MTU - 80))
  local legacy_rt=$((1000 + TUN_ID))
  local base_mark=$((10000 + TUN_ID * 10))

  if [[ "$LOCATION" == "1" ]]; then
    clear_nat_tag "$TUN_NAME"
    clear_nat_tag "${TUN_NAME}-FO"
    clear_ecmp_chain "$TUN_ID"
  fi

  local l dev
  for l in 1 2 3 4; do
    dev=$(get_lane_dev "$TUN_ID" "$l")
    local lane_mark=$((base_mark + l))

    if [[ "$LOCATION" == "1" ]]; then
      while iptables -w -t nat -D POSTROUTING -o "$dev" -j SNAT --to-source "$IP_LOCAL_IRAN" 2>/dev/null; do :; done
      while iptables -w -t nat -D POSTROUTING -o "$dev" -j SNAT --to-source "10.12.${TUN_ID}.2" 2>/dev/null; do :; done
      while iptables -w -t nat -D POSTROUTING -o "$dev" -j MASQUERADE 2>/dev/null; do :; done

      while iptables -w -D FORWARD -i "$dev" -j ACCEPT 2>/dev/null; do :; done
      while iptables -w -D FORWARD -o "$dev" -j ACCEPT 2>/dev/null; do :; done

      while iptables -w -t mangle -D FORWARD -o "$dev" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss" 2>/dev/null; do :; done
      while iptables -w -t mangle -D FORWARD -i "$dev" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss" 2>/dev/null; do :; done
      while iptables -w -t mangle -D FORWARD -o "$dev" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$legacy_mss" 2>/dev/null; do :; done
      while iptables -w -t mangle -D FORWARD -i "$dev" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$legacy_mss" 2>/dev/null; do :; done
      while iptables -w -t mangle -D FORWARD -o "$dev" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360 2>/dev/null; do :; done
      while iptables -w -t mangle -D FORWARD -i "$dev" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1360 2>/dev/null; do :; done
      while iptables -w -t mangle -D FORWARD -o "$dev" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done
      while iptables -w -t mangle -D FORWARD -i "$dev" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done

      while iptables -w -t mangle -D FORWARD -i "$dev" -m length --length 0:256 -j TOS --set-tos Minimize-Delay 2>/dev/null; do :; done
      while iptables -w -t mangle -D FORWARD -o "$dev" -m length --length 0:256 -j TOS --set-tos Minimize-Delay 2>/dev/null; do :; done
    else
      while iptables -w -t mangle -D POSTROUTING -o "$dev" -m length --length 0:256 -j TOS --set-tos Minimize-Delay 2>/dev/null; do :; done
    fi

    while iptables -w -t mangle -D PREROUTING -i "$dev" -j CONNMARK --set-mark "$legacy_rt" 2>/dev/null; do :; done
    while iptables -w -t mangle -D PREROUTING -i "$dev" -j CONNMARK --set-mark "$lane_mark" 2>/dev/null; do :; done
    while iptables -w -t mangle -D OUTPUT -m connmark --mark "$lane_mark" -j CONNMARK --restore-mark 2>/dev/null; do :; done
    while ip rule del fwmark "$lane_mark" table "$lane_mark" 2>/dev/null; do :; done
    ip route flush table "$lane_mark" 2>/dev/null || true

    tc qdisc del dev "$dev" root 2>/dev/null || true
    ip link set "$dev" down 2>/dev/null || true
    ip link del "$dev" 2>/dev/null || true
    ip tunnel del "$dev" 2>/dev/null || true
  done

  while iptables -w -t mangle -D OUTPUT -m connmark --mark "$legacy_rt" -j CONNMARK --restore-mark 2>/dev/null; do :; done
  while ip rule del fwmark "$legacy_rt" table "$legacy_rt" 2>/dev/null; do :; done
  ip route flush table "$legacy_rt" 2>/dev/null || true

  ip route del "10.12.${TUN_ID}.1/32" 2>/dev/null || true
  ip route del "10.12.${TUN_ID}.2/32" 2>/dev/null || true
  ip addr del "10.12.${TUN_ID}.1/32" dev lo 2>/dev/null || true
  ip addr del "10.12.${TUN_ID}.2/32" dev lo 2>/dev/null || true
}

apply_tunnel() {
  local conf="$1"
  local TUN_ID="" TUN_NAME="" LOCATION="" IP_IRAN="" IP_FOREIGN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" PORTS="" MTU="" REAL_IP="" ECMP_LANES=""
  # shellcheck disable=SC1090
  source "$conf"
  MTU="${MTU:-$DEFAULT_MTU}"
  REAL_IP="${REAL_IP:-0}"
  [[ "$REAL_IP" == "2" ]] && REAL_IP="1"
  ECMP_LANES="${ECMP_LANES:-1}"
  local mss=$((MTU - 40))
  local base_mark=$((10000 + TUN_ID * 10))

  remove_tunnel_runtime "$conf"

  local local_ip remote_ip
  if [[ "$LOCATION" == "1" ]]; then
    local_ip="$IP_IRAN"
    remote_ip="$IP_FOREIGN"
  else
    local_ip="$IP_FOREIGN"
    remote_ip="$IP_IRAN"
  fi

  modprobe ip_gre 2>/dev/null || true
  iptables -w -C INPUT -p gre -j ACCEPT 2>/dev/null || iptables -w -I INPUT -p gre -j ACCEPT

  local nexthop_args=()
  local l
  for (( l=1; l<=ECMP_LANES; l++ )); do
    local lane_dev lane_key lane_f lane_i lane_net
    lane_dev=$(get_lane_dev "$TUN_ID" "$l")
    if (( l == 1 )); then
      lane_key="$TUN_ID"
    else
      lane_key=$((TUN_ID * 100 + l))
    fi
    lane_f=$(get_lane_foreign_ip "$TUN_ID" "$l")
    lane_i=$(get_lane_iran_ip "$TUN_ID" "$l")
    lane_net=$(get_lane_subnet "$TUN_ID" "$l")

    create_gre_iface "$lane_dev" "$local_ip" "$remote_ip" "$lane_key" "$MTU" || return 1
    if [[ "$LOCATION" == "1" ]]; then
      ip addr add "${lane_i}/30" dev "$lane_dev"
      ip route replace "$lane_net" dev "$lane_dev" proto kernel scope link src "$lane_i" initcwnd 32 initrwnd 32 2>/dev/null || true
      nexthop_args+=(nexthop via "$lane_f" dev "$lane_dev" weight 1)
    else
      ip addr add "${lane_f}/30" dev "$lane_dev"
      ip route replace "$lane_net" dev "$lane_dev" proto kernel scope link src "$lane_f" initcwnd 32 initrwnd 32 2>/dev/null || true
      nexthop_args+=(nexthop via "$lane_i" dev "$lane_dev" weight 1)
    fi
  done

  if (( ECMP_LANES > 1 )); then
    if [[ "$LOCATION" == "1" ]]; then
      ip addr replace "10.12.${TUN_ID}.2/32" dev lo
      ip route replace "10.12.${TUN_ID}.1/32" src "10.12.${TUN_ID}.2" initcwnd 32 initrwnd 32 "${nexthop_args[@]}" 2>/dev/null || \
        ip route replace "10.12.${TUN_ID}.1/32" src "10.12.${TUN_ID}.2" "${nexthop_args[@]}"
    else
      ip addr replace "10.12.${TUN_ID}.1/32" dev lo
      ip route replace "10.12.${TUN_ID}.2/32" src "10.12.${TUN_ID}.1" initcwnd 32 initrwnd 32 "${nexthop_args[@]}" 2>/dev/null || \
        ip route replace "10.12.${TUN_ID}.2/32" src "10.12.${TUN_ID}.1" "${nexthop_args[@]}"
    fi
  fi

  optimize_kernel "$LOCATION"

  local target_ip snat_ip
  target_ip=$(get_tunnel_target_ip "$TUN_ID" "$ECMP_LANES")
  snat_ip=$(get_tunnel_snat_ip "$TUN_ID" "$ECMP_LANES")

  if [[ "$LOCATION" == "1" ]]; then
    iptables -w -C FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || \
      iptables -w -I FORWARD 1 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

    for (( l=1; l<=ECMP_LANES; l++ )); do
      local dev lane_f lane_mark
      dev=$(get_lane_dev "$TUN_ID" "$l")
      lane_f=$(get_lane_foreign_ip "$TUN_ID" "$l")
      lane_mark=$((base_mark + l))

      iptables -w -C FORWARD -i "$dev" -j ACCEPT 2>/dev/null || iptables -w -A FORWARD -i "$dev" -j ACCEPT
      iptables -w -C FORWARD -o "$dev" -j ACCEPT 2>/dev/null || iptables -w -A FORWARD -o "$dev" -j ACCEPT

      iptables -w -t mangle -C FORWARD -o "$dev" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss" 2>/dev/null || \
        iptables -w -t mangle -A FORWARD -o "$dev" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss"
      iptables -w -t mangle -C FORWARD -i "$dev" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss" 2>/dev/null || \
        iptables -w -t mangle -A FORWARD -i "$dev" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss"

      if (( ECMP_LANES > 1 )); then
        ip route replace default via "$lane_f" dev "$dev" initcwnd 32 initrwnd 32 table "$lane_mark"
        ip rule add fwmark "$lane_mark" table "$lane_mark"
      fi

      if [[ "$REAL_IP" != "1" ]]; then
        iptables -w -t nat -C POSTROUTING -o "$dev" -j SNAT --to-source "$snat_ip" 2>/dev/null || \
          iptables -w -t nat -A POSTROUTING -o "$dev" -j SNAT --to-source "$snat_ip"
      fi
    done

    setup_iran_ecmp_pinning "$TUN_ID" "$ECMP_LANES" "$PORTS"
    apply_port_rules "$TUN_NAME" "$target_ip" "$PORTS" "all" || return 1
  else
    for (( l=1; l<=ECMP_LANES; l++ )); do
      local dev lane_i lane_mark
      dev=$(get_lane_dev "$TUN_ID" "$l")
      lane_i=$(get_lane_iran_ip "$TUN_ID" "$l")
      lane_mark=$((base_mark + l))

      if [[ "$REAL_IP" == "1" ]]; then
        iptables -w -t mangle -A PREROUTING -i "$dev" -j CONNMARK --set-mark "$lane_mark"
        iptables -w -t mangle -A OUTPUT -m connmark --mark "$lane_mark" -j CONNMARK --restore-mark
        ip route replace default via "$lane_i" dev "$dev" initcwnd 32 initrwnd 32 table "$lane_mark"
        ip rule add fwmark "$lane_mark" table "$lane_mark"
      fi
    done

    iptables -w -C INPUT ! -i NECO+ -p icmp -j DROP 2>/dev/null || \
      iptables -w -A INPUT ! -i NECO+ -p icmp -j DROP
  fi

  return 0
}

apply_protocol_split() {
  clear_nat_tag "NECO-SPLIT-TCP"
  clear_nat_tag "NECO-SPLIT-UDP"

  [[ ! -f "$SPLIT_CONF" ]] && return 0

  local SPLIT_ENABLED="0" TCP_TUN_ID="" UDP_TUN_ID="" SPLIT_PORTS=""
  # shellcheck disable=SC1090
  source "$SPLIT_CONF"

  [[ "$SPLIT_ENABLED" != "1" || -z "$TCP_TUN_ID" || -z "$UDP_TUN_ID" || -z "$SPLIT_PORTS" ]] && return 0

  local tcp_conf="$CONFIG_DIR/tun_${TCP_TUN_ID}.conf"
  local udp_conf="$CONFIG_DIR/tun_${UDP_TUN_ID}.conf"
  [[ ! -f "$tcp_conf" || ! -f "$udp_conf" ]] && return 1

  local tcp_lanes="1" udp_lanes="1"
  tcp_lanes=$(grep -E '^ECMP_LANES=' "$tcp_conf" | cut -d'"' -f2)
  udp_lanes=$(grep -E '^ECMP_LANES=' "$udp_conf" | cut -d'"' -f2)

  local tcp_target udp_target
  tcp_target=$(get_tunnel_target_ip "$TCP_TUN_ID" "${tcp_lanes:-1}")
  udp_target=$(get_tunnel_target_ip "$UDP_TUN_ID" "${udp_lanes:-1}")

  apply_port_rules "NECO-SPLIT-TCP" "$tcp_target" "$SPLIT_PORTS" "tcp" || return 1
  apply_port_rules "NECO-SPLIT-UDP" "$udp_target" "$SPLIT_PORTS" "udp" || return 1
  return 0
}

restore_all() {
  shopt -s nullglob
  local files=("$CONFIG_DIR"/tun_*.conf)
  shopt -u nullglob

  if [[ ${#files[@]} -eq 0 ]]; then
    optimize_kernel "2"
    setup_flowtable_offload
    return
  fi

  for conf in "${files[@]}"; do
    apply_tunnel "$conf"
  done

  if [[ -f "$FAILOVER_CONF" ]]; then
    sed -i 's|^FAILOVER_ACTIVE=.*|FAILOVER_ACTIVE="0"|' "$FAILOVER_CONF" 2>/dev/null || true
  fi

  apply_protocol_split >/dev/null 2>&1 || true
  setup_flowtable_offload
}

measure_tunnel_metrics() {
  local dev="$1"
  local peer_ip="$2"
  if ! ip link show "$dev" >/dev/null 2>&1; then
    echo "100|9999|9999"
    return
  fi
  local out loss rtt_line avg jitter
  out=$(ping -I "$dev" -c 8 -i 0.15 -W 1 "$peer_ip" 2>/dev/null)
  loss=$(echo "$out" | awk -F',' '/packet loss/ {gsub(/[^0-9]/,"",$3); print $3}')
  rtt_line=$(echo "$out" | awk -F'=' '/rtt|round-trip/ {print $2}')
  avg=$(echo "$rtt_line" | awk -F'/' '{printf "%.0f", $2}')
  jitter=$(echo "$rtt_line" | awk -F'/' '{gsub(/ ms/,"",$4); printf "%.0f", $4}')

  [[ -z "$loss" ]] && loss=100
  [[ -z "$avg" || "$avg" == "0" ]] && avg=9999
  [[ -z "$jitter" ]] && jitter=9999
  echo "${loss}|${avg}|${jitter}"
}

watchdog_loop() {
  local healthy_streak=0
  while true; do
    shopt -s nullglob
    local files=("$CONFIG_DIR"/tun_*.conf)
    shopt -u nullglob

    for conf in "${files[@]}"; do
      local TUN_ID="" TUN_NAME="" LOCATION="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" ECMP_LANES=""
      # shellcheck disable=SC1090
      source "$conf"
      ECMP_LANES="${ECMP_LANES:-1}"

      local target_ip need_rebuild=0
      if [[ "$LOCATION" == "1" ]]; then
        target_ip="$IP_LOCAL_FOREIGN"
      else
        target_ip="$IP_LOCAL_IRAN"
      fi

      local dev
      for dev in $(get_tunnel_ifaces "$TUN_ID" "$ECMP_LANES"); do
        if ! ip link show "$dev" >/dev/null 2>&1; then
          need_rebuild=1
          break
        fi
      done

      if [[ "$need_rebuild" -eq 0 ]] && ! ping -I "$TUN_NAME" -c 3 -W 2 "$target_ip" >/dev/null 2>&1; then
        need_rebuild=1
      fi

      if [[ "$need_rebuild" -eq 1 ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] $TUN_NAME unresponsive ($target_ip). Rebuilding tunnel & ECMP lanes..." >> "$WATCHDOG_LOG"
        apply_tunnel "$conf" >/dev/null 2>&1
        apply_protocol_split >/dev/null 2>&1 || true
        setup_flowtable_offload
      fi
    done

    # Latency, Jitter & Packet Loss Smart Failover (runs on IRAN server)
    if [[ -f "$FAILOVER_CONF" ]]; then
      local FAILOVER_ENABLED="0" PRIMARY_ID="" BACKUP_ID="" FAILOVER_ACTIVE="0" MAX_LOSS="15" MAX_PING="120" MAX_JITTER="35"
      # shellcheck disable=SC1090
      source "$FAILOVER_CONF"
      MAX_LOSS="${MAX_LOSS:-15}"
      MAX_PING="${MAX_PING:-120}"
      MAX_JITTER="${MAX_JITTER:-35}"

      if [[ "$FAILOVER_ENABLED" == "1" && -n "$PRIMARY_ID" && -n "$BACKUP_ID" ]]; then
        local p_conf="$CONFIG_DIR/tun_${PRIMARY_ID}.conf"
        local b_conf="$CONFIG_DIR/tun_${BACKUP_ID}.conf"

        if [[ -f "$p_conf" && -f "$b_conf" ]]; then
          local p_loc="" p_ping_peer="" p_ports="" p_name="" p_lanes="1"
          local b_ping_peer="" b_name="" b_lanes="1"
          p_loc=$(grep -E '^LOCATION=' "$p_conf" | cut -d'"' -f2)
          p_ping_peer=$(grep -E '^IP_LOCAL_FOREIGN=' "$p_conf" | cut -d'"' -f2)
          p_ports=$(grep -E '^PORTS=' "$p_conf" | cut -d'"' -f2)
          p_name=$(grep -E '^TUN_NAME=' "$p_conf" | cut -d'"' -f2)
          p_lanes=$(grep -E '^ECMP_LANES=' "$p_conf" | cut -d'"' -f2)
          p_lanes="${p_lanes:-1}"

          b_ping_peer=$(grep -E '^IP_LOCAL_FOREIGN=' "$b_conf" | cut -d'"' -f2)
          b_name=$(grep -E '^TUN_NAME=' "$b_conf" | cut -d'"' -f2)
          b_lanes=$(grep -E '^ECMP_LANES=' "$b_conf" | cut -d'"' -f2)
          b_lanes="${b_lanes:-1}"

          local p_dnat_target b_dnat_target
          p_dnat_target=$(get_tunnel_target_ip "$PRIMARY_ID" "$p_lanes")
          b_dnat_target=$(get_tunnel_target_ip "$BACKUP_ID" "$b_lanes")

          if [[ "$p_loc" == "1" && -n "$p_ports" ]]; then
            local p_metrics p_loss p_avg p_jit
            p_metrics=$(measure_tunnel_metrics "$p_name" "$p_ping_peer")
            p_loss="${p_metrics%%|*}"
            local rest="${p_metrics#*|}"
            p_avg="${rest%%|*}"
            p_jit="${rest##*|}"

            if [[ "$FAILOVER_ACTIVE" == "0" ]]; then
              if (( p_loss >= MAX_LOSS || p_avg > MAX_PING || p_jit > MAX_JITTER )); then
                local b_metrics b_loss b_avg b_jit
                b_metrics=$(measure_tunnel_metrics "$b_name" "$b_ping_peer")
                b_loss="${b_metrics%%|*}"
                local brest="${b_metrics#*|}"
                b_avg="${brest%%|*}"
                b_jit="${brest##*|}"

                if (( b_loss < MAX_LOSS && b_loss <= p_loss )); then
                  clear_nat_tag "$p_name"
                  clear_nat_tag "${b_name}-FO"
                  apply_port_rules "${b_name}-FO" "$b_dnat_target" "$p_ports" "all"
                  sed -i 's|^FAILOVER_ACTIVE=.*|FAILOVER_ACTIVE="1"|' "$FAILOVER_CONF"
                  healthy_streak=0
                  echo "[$(date '+%Y-%m-%d %H:%M:%S')] [SMART FAILOVER] $p_name degraded (loss:${p_loss}%, ping:${p_avg}ms, jitter:${p_jit}ms). Switched to $b_name (loss:${b_loss}%, ping:${b_avg}ms, jitter:${b_jit}ms)!" >> "$WATCHDOG_LOG"
                fi
              fi
            else
              local safe_loss=$(( MAX_LOSS / 2 ))
              (( safe_loss < 5 )) && safe_loss=5
              if (( p_loss <= safe_loss && p_avg <= MAX_PING && p_jit <= MAX_JITTER )); then
                ((healthy_streak++))
                if (( healthy_streak >= 2 )); then
                  clear_nat_tag "${b_name}-FO"
                  clear_nat_tag "$p_name"
                  apply_port_rules "$p_name" "$p_dnat_target" "$p_ports" "all"
                  sed -i 's|^FAILOVER_ACTIVE=.*|FAILOVER_ACTIVE="0"|' "$FAILOVER_CONF"
                  healthy_streak=0
                  echo "[$(date '+%Y-%m-%d %H:%M:%S')] [SMART FAILBACK] $p_name recovered (loss:${p_loss}%, ping:${p_avg}ms, jitter:${p_jit}ms). Restored ports -> $p_name!" >> "$WATCHDOG_LOG"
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
  echo -e "\n${CYAN}--- تنظیم سوئیچ هوشمند بر اساس پینگ، جیتر و پکت‌لاس ---${RESET}"
  read -r -p "شماره تانل اصلی (Primary Tunnel ID): " P_ID
  read -r -p "شماره تانل پشتیبان (Backup Tunnel ID): " B_ID

  if [[ "$P_ID" == "$B_ID" || ! -f "$CONFIG_DIR/tun_${P_ID}.conf" || ! -f "$CONFIG_DIR/tun_${B_ID}.conf" ]]; then
    echo -e "${RED}[!] شماره تانل‌ها نامعتبر یا تکراری است.${RESET}"
    return
  fi

  read -r -p "حداکثر پکت‌لاس مجاز (%) [پیش‌فرض: 15]: " IN_LOSS
  IN_LOSS="${IN_LOSS:-15}"
  read -r -p "حداکثر پینگ مجاز (ms) [پیش‌فرض: 120]: " IN_PING
  IN_PING="${IN_PING:-120}"
  read -r -p "حداکثر جیتر/نوسان مجاز (ms) [پیش‌فرض: 35]: " IN_JIT
  IN_JIT="${IN_JIT:-35}"

  cat <<EOF > "$FAILOVER_CONF"
FAILOVER_ENABLED="1"
PRIMARY_ID="$P_ID"
BACKUP_ID="$B_ID"
FAILOVER_ACTIVE="0"
MAX_LOSS="$IN_LOSS"
MAX_PING="$IN_PING"
MAX_JITTER="$IN_JIT"
EOF
  echo -e "${GREEN}[+] Smart Failover فعال شد: NECO-${P_ID} -> NECO-${B_ID} (Loss>=${IN_LOSS}% | Ping>${IN_PING}ms | Jitter>${IN_JIT}ms)${RESET}"
}

manage_watchdog() {
  local status_txt fo_txt="غیرفعال"
  if systemctl is-active --quiet neco-watchdog.service 2>/dev/null; then
    status_txt="${GREEN}فعال (ACTIVE - چک هر ۳۰ ثانیه)${RESET}"
  else
    status_txt="${RED}غیرفعال (INACTIVE)${RESET}"
  fi

  if [[ -f "$FAILOVER_CONF" ]]; then
    local FAILOVER_ENABLED="0" PRIMARY_ID="" BACKUP_ID="" FAILOVER_ACTIVE="0" MAX_LOSS="15" MAX_PING="120" MAX_JITTER="35"
    # shellcheck disable=SC1090
    source "$FAILOVER_CONF"
    if [[ "$FAILOVER_ENABLED" == "1" ]]; then
      if [[ "$FAILOVER_ACTIVE" == "1" ]]; then
        fo_txt="${YELLOW}فعال (در حال حاضر روی پشتیبان NECO-${BACKUP_ID})${RESET}"
      else
        fo_txt="${GREEN}فعال (NECO-${PRIMARY_ID} -> NECO-${BACKUP_ID} | Loss:${MAX_LOSS}%, Ping:${MAX_PING}ms, Jit:${MAX_JITTER}ms)${RESET}"
      fi
    fi
  fi

  echo -e "\n${CYAN}--- نگهبان خودکار اتصال و Failover هوشمند پینگ/جیتر ---${RESET}"
  echo -e "وضعیت Watchdog:       $status_txt"
  echo -e "وضعیت Smart Failover: $fo_txt"
  echo "-------------------------------------------------------------------"
  echo "1 - فعال‌سازی و دائمی کردن Watchdog"
  echo "2 - غیرفعال‌سازی Watchdog"
  echo "3 - تنظیم Smart Failover (بر اساس پکت‌لاس، پینگ و جیتر)"
  echo "4 - غیرفعال‌سازی Smart Failover"
  echo "5 - مشاهده گزارش قطعی‌ها و سوئیچ‌ها (Log)"
  echo "0 - بازگشت"
  read -r -p "یک گزینه را انتخاب کنید: " WD_CHOICE

  case "$WD_CHOICE" in
    1)
      cat <<EOF > "$WATCHDOG_SERVICE"
[Unit]
Description=NECO GRE Auto-Heal & Latency/Jitter Failover Watchdog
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

manage_protocol_split() {
  if [[ "$(detect_server_role)" != "1" ]]; then
    echo -e "${YELLOW}[!] تفکیک ترافیک TCP و UDP فقط روی سرور ایران (IRAN) کاربرد دارد.${RESET}"
    return
  fi

  local sp_status="${RED}غیرفعال${RESET}"
  if [[ -f "$SPLIT_CONF" ]]; then
    local SPLIT_ENABLED="0" TCP_TUN_ID="" UDP_TUN_ID="" SPLIT_PORTS=""
    # shellcheck disable=SC1090
    source "$SPLIT_CONF"
    if [[ "$SPLIT_ENABLED" == "1" ]]; then
      sp_status="${GREEN}فعال -> TCP روی NECO-${TCP_TUN_ID} | UDP روی NECO-${UDP_TUN_ID} (پورت‌ها: ${SPLIT_PORTS})${RESET}"
    fi
  fi

  echo -e "\n${CYAN}--- تفکیک ترافیک TCP و UDP بین دو تانل (Protocol Split Routing) ---${RESET}"
  echo -e "وضعیت فعلی: $sp_status"
  echo "با این قابلیت می‌توانید ترافیک دانلود/وب (TCP) را به یک سرور پرسرعت"
  echo "و ترافیک گیم/تماس صوتی (UDP) را هم‌زمان به یک سرور کم‌پینگ بفرستید."
  echo "-------------------------------------------------------------------"
  echo "1 - فعال‌سازی و تنظیم تفکیک TCP / UDP"
  echo "2 - غیرفعال‌سازی تفکیک ترافیک"
  echo "0 - بازگشت"
  read -r -p "انتخاب (0-2): " SP_CHOICE

  case "$SP_CHOICE" in
    1)
      list_tunnels || return
      echo ""
      read -r -p "شماره تانل مخصوص TCP (سرور پرسرعت دانلود): " T_TCP
      read -r -p "شماره تانل مخصوص UDP (سرور کم‌پینگ گیم): " T_UDP
      if [[ ! -f "$CONFIG_DIR/tun_${T_TCP}.conf" || ! -f "$CONFIG_DIR/tun_${T_UDP}.conf" ]]; then
        echo -e "${RED}[!] شماره تانل‌ها نامعتبر است. هر دو تانل باید از قبل ساخته شده باشند.${RESET}"
        return
      fi
      read -r -p "پورت‌های مشترک برای تفکیک (مثلاً 443,8443): " SP_PORTS
      SP_PORTS="${SP_PORTS// /}"
      SP_PORTS="${SP_PORTS//-/:}"
      if [[ -z "$SP_PORTS" ]]; then
        echo -e "${RED}[!] لیست پورت‌ها نمی‌تواند خالی باشد.${RESET}"
        return
      fi
      cat <<EOF > "$SPLIT_CONF"
SPLIT_ENABLED="1"
TCP_TUN_ID="$T_TCP"
UDP_TUN_ID="$T_UDP"
SPLIT_PORTS="$SP_PORTS"
EOF
      if apply_protocol_split; then
        setup_flowtable_offload
        echo -e "${GREEN}[+] تفکیک ترافیک فعال شد: TCP -> NECO-${T_TCP} | UDP -> NECO-${T_UDP} (Ports: ${SP_PORTS})${RESET}"
      else
        echo -e "${RED}[!] خطا در اعمال قوانین تفکیک ترافیک.${RESET}"
      fi
      ;;
    2)
      rm -f "$SPLIT_CONF"
      clear_nat_tag "NECO-SPLIT-TCP"
      clear_nat_tag "NECO-SPLIT-UDP"
      restore_all
      echo -e "${YELLOW}[*] تفکیک ترافیک غیرفعال شد و همه تانل‌ها به حالت عادی برگشتند.${RESET}"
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
  local TUN_ID="" TUN_NAME="" LOCATION="" IP_IRAN="" IP_FOREIGN="" MTU="" REAL_IP="" ECMP_LANES=""
  # shellcheck disable=SC1090
  source "$conf"
  MTU="${MTU:-$DEFAULT_MTU}"
  REAL_IP="${REAL_IP:-0}"
  [[ "$REAL_IP" == "2" ]] && REAL_IP="1"
  ECMP_LANES="${ECMP_LANES:-1}"

  local peer_loc="2" peer_label="FOREIGN (خارج)"
  if [[ "$LOCATION" == "2" ]]; then
    peer_loc="1"
    peer_label="IRAN (ایران)"
  fi

  local sync_cmd="curl -fsSL --connect-timeout 10 --max-time 30 \"${REPO_RAW_URL}?t=\$(date +%s)\" -o /tmp/neco-gre.new && grep -q \"END OF NECO-GRE\" /tmp/neco-gre.new && mv /tmp/neco-gre.new /usr/local/bin/neco-gre && chmod +x /usr/local/bin/neco-gre && sudo neco-gre --quick-add --id ${TUN_ID} --loc ${peer_loc} --iran ${IP_IRAN} --foreign ${IP_FOREIGN} --mtu ${MTU} --mode ${REAL_IP} --lanes ${ECMP_LANES}"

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
  local TUN_ID="" LOCATION="" IP_IRAN="" IP_FOREIGN="" MTU="$DEFAULT_MTU" REAL_IP="0" ECMP_LANES="1" PORTS=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --id) TUN_ID="$2"; shift 2 ;;
      --loc) LOCATION="$2"; shift 2 ;;
      --iran) IP_IRAN="$2"; shift 2 ;;
      --foreign) IP_FOREIGN="$2"; shift 2 ;;
      --mtu) MTU="$2"; shift 2 ;;
      --mode) REAL_IP="$2"; shift 2 ;;
      --lanes) ECMP_LANES="$2"; shift 2 ;;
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

  [[ "$REAL_IP" == "2" ]] && REAL_IP="1"
  if [[ "$REAL_IP" != "0" && "$REAL_IP" != "1" ]]; then
    REAL_IP="0"
  fi

  if ! [[ "$ECMP_LANES" =~ ^[0-9]+$ ]] || (( ECMP_LANES < 1 || ECMP_LANES > 4 )); then
    ECMP_LANES="1"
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
ECMP_LANES="$ECMP_LANES"
EOF

  if apply_tunnel "$conf"; then
    setup_systemd
    apply_protocol_split >/dev/null 2>&1 || true
    setup_flowtable_offload
    local mode_txt="SNAT"
    [[ "$REAL_IP" == "1" ]] && mode_txt="REAL-IP"

    echo -e "\n${GREEN}[+] One-Click Sync Complete! Tunnel $TUN_NAME [${mode_txt} | ${ECMP_LANES}x Lanes] is active & saved!${RESET}"
    if [[ "$LOCATION" == "1" ]]; then
      echo -e "${YELLOW}    Role: IRAN | MTU: $MTU | Ports: $PORTS${RESET}"
    else
      echo -e "${YELLOW}    Role: FOREIGN | MTU: $MTU${RESET}"
    fi

    local l unsynced=0
    for (( l=1; l<=ECMP_LANES; l++ )); do
      local l_dev l_peer
      l_dev=$(get_lane_dev "$TUN_ID" "$l")
      if [[ "$LOCATION" == "1" ]]; then
        l_peer=$(get_lane_foreign_ip "$TUN_ID" "$l")
      else
        l_peer=$(get_lane_iran_ip "$TUN_ID" "$l")
      fi
      if ping -I "$l_dev" -c 2 -W 2 "$l_peer" >/dev/null 2>&1; then
        echo -e "    ${GREEN}[OK] Lane ${l} ($l_dev <-> $l_peer) is UP${RESET}"
      else
        unsynced=1
        echo -e "    ${YELLOW}[..] Lane ${l} ($l_dev <-> $l_peer) waiting for peer${RESET}"
      fi
    done

    if [[ "$unsynced" -eq 0 ]]; then
      echo -e "${GREEN}[+] All ${ECMP_LANES}x GRE lanes are UP and synced!${RESET}"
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

  read -r -p "Enter MTU (1280-1472, e.g. 1360 for gaming) [Default: ${DEFAULT_MTU}]: " MTU
  MTU="${MTU:-$DEFAULT_MTU}"
  if ! [[ "$MTU" =~ ^[0-9]+$ ]] || (( MTU < 1280 || MTU > 1472 )); then
    echo -e "${RED}[!] MTU must be between 1280 and 1472.${RESET}"
    return
  fi

  read -r -p "Enter Parallel ECMP Lanes (1-4, must match on both servers) [Default: 1]: " ECMP_LANES
  ECMP_LANES="${ECMP_LANES:-1}"
  if ! [[ "$ECMP_LANES" =~ ^[0-9]+$ ]] || (( ECMP_LANES < 1 || ECMP_LANES > 4 )); then
    echo -e "${RED}[!] ECMP Lanes must be between 1 and 4.${RESET}"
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

  echo -e "\nSelect IP Forwarding Mode (must match on BOTH IRAN & FOREIGN):"
  echo -e "1 - ${YELLOW}SNAT Mode (Default)${RESET}            -> استاندارد (آی‌پی تانل به خارج می‌رسد)"
  echo -e "2 - ${GREEN}Real-IP Mode (3x-ui IP Limit)${RESET} -> انتقال آی‌پی واقعی کاربر به خارج (سازگار با ۱ تا ۴ کانال)"
  read -r -p "Enter mode (1 or 2) [Default: 1]: " MODE_CHOICE
  MODE_CHOICE="${MODE_CHOICE:-1}"

  local REAL_IP="0"
  [[ "$MODE_CHOICE" == "2" ]] && REAL_IP="1"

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
ECMP_LANES="$ECMP_LANES"
EOF

  if apply_tunnel "$conf"; then
    setup_systemd
    apply_protocol_split >/dev/null 2>&1 || true
    setup_flowtable_offload
    local mode_txt="SNAT"
    [[ "$REAL_IP" == "1" ]] && mode_txt="REAL-IP (3x-ui IP Limit Ready)"
    echo -e "${GREEN}[+] Tunnel $TUN_NAME created [${mode_txt} | ${ECMP_LANES}x Lanes] with full hardware & kernel optimizations!${RESET}"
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

  printf "%-4s %-9s %-8s %-9s %-6s %-16s %-13s %-5s %-15s %-14s %-6s\n" "ID" "NAME" "ROLE" "MODE" "LANES" "PEER IP" "LOCAL TUN" "MTU" "PORTS" "TRAFFIC" "STATUS"
  echo "--------------------------------------------------------------------------------------------------------------------"

  for conf in "${files[@]}"; do
    local TUN_ID="" TUN_NAME="" LOCATION="" IP_IRAN="" IP_FOREIGN="" IP_LOCAL_IRAN="" IP_LOCAL_FOREIGN="" PORTS="" MTU="" REAL_IP="" ECMP_LANES=""
    # shellcheck disable=SC1090
    source "$conf"
    MTU="${MTU:-$DEFAULT_MTU}"
    REAL_IP="${REAL_IP:-0}"
    [[ "$REAL_IP" == "2" ]] && REAL_IP="1"
    ECMP_LANES="${ECMP_LANES:-1}"

    local role peer_ip local_tun ports_disp status traffic_disp mode_disp
    if [[ "$REAL_IP" == "1" ]]; then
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
      local rx_total=0 tx_total=0 dev
      for dev in $(get_tunnel_ifaces "$TUN_ID" "$ECMP_LANES"); do
        local rb tb
        rb=$(cat "/sys/class/net/${dev}/statistics/rx_bytes" 2>/dev/null || echo 0)
        tb=$(cat "/sys/class/net/${dev}/statistics/tx_bytes" 2>/dev/null || echo 0)
        rx_total=$((rx_total + rb))
        tx_total=$((tx_total + tb))
      done
      traffic_disp="$(human_bytes "$rx_total")/$(human_bytes "$tx_total")"
    else
      status="${RED}DOWN${RESET}"
      traffic_disp="-"
    fi

    printf "%-4s %-9s %-8s %-9s %-6s %-16s %-13s %-5s %-15s %-14s %b\n" "$TUN_ID" "$TUN_NAME" "$role" "$mode_disp" "${ECMP_LANES}x" "$peer_ip" "$local_tun" "$MTU" "$ports_disp" "$traffic_disp" "$status"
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
    apply_protocol_split >/dev/null 2>&1 || true
    setup_flowtable_offload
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
    apply_protocol_split >/dev/null 2>&1 || true
    setup_flowtable_offload
    echo -e "${GREEN}[+] MTU updated for $TUN_NAME -> $NEW_MTU (MSS auto-adjusted to $((NEW_MTU - 40)))${RESET}"
    print_peer_sync_command "$conf"
  else
    echo -e "${RED}[!] Failed to reapply tunnel $TUN_NAME.${RESET}"
  fi
}

edit_ecmp_lanes() {
  list_tunnels || return
  echo ""
  read -r -p "Enter Tunnel ID to configure Parallel ECMP Lanes: " TUN_ID
  local conf="$CONFIG_DIR/tun_${TUN_ID}.conf"

  if [[ ! -f "$conf" ]]; then
    echo -e "${RED}[!] Tunnel ID $TUN_ID not found.${RESET}"
    return
  fi

  local TUN_NAME="" ECMP_LANES=""
  # shellcheck disable=SC1090
  source "$conf"
  ECMP_LANES="${ECMP_LANES:-1}"

  echo -e "Current ECMP Lanes for ${CYAN}$TUN_NAME${RESET}: ${YELLOW}${ECMP_LANES}x${RESET}"
  read -r -p "Enter NEW number of parallel lanes (1-4): " NEW_LANES
  if ! [[ "$NEW_LANES" =~ ^[0-9]+$ ]] || (( NEW_LANES < 1 || NEW_LANES > 4 )); then
    echo -e "${RED}[!] ECMP Lanes must be between 1 and 4.${RESET}"
    return
  fi

  remove_tunnel_runtime "$conf"
  if grep -q '^ECMP_LANES=' "$conf"; then
    sed -i "s|^ECMP_LANES=.*|ECMP_LANES=\"$NEW_LANES\"|" "$conf"
  else
    echo "ECMP_LANES=\"$NEW_LANES\"" >> "$conf"
  fi

  if apply_tunnel "$conf"; then
    apply_protocol_split >/dev/null 2>&1 || true
    setup_flowtable_offload
    echo -e "${GREEN}[+] $TUN_NAME updated to ${NEW_LANES}x Parallel Lanes!${RESET}"
    print_peer_sync_command "$conf"
  else
    echo -e "${RED}[!] Failed to reapply tunnel $TUN_NAME.${RESET}"
  fi
}

toggle_real_ip() {
  list_tunnels || return
  echo ""
  read -r -p "Enter Tunnel ID to toggle Real-IP / SNAT mode: " TUN_ID
  local conf="$CONFIG_DIR/tun_${TUN_ID}.conf"

  if [[ ! -f "$conf" ]]; then
    echo -e "${RED}[!] Tunnel ID $TUN_ID not found.${RESET}"
    return
  fi

  local TUN_NAME="" REAL_IP=""
  # shellcheck disable=SC1090
  source "$conf"
  REAL_IP="${REAL_IP:-0}"
  [[ "$REAL_IP" == "2" ]] && REAL_IP="1"

  local new_mode="1" mode_label="Real-IP Mode (انتقال آی‌پی واقعی کاربر)"
  if [[ "$REAL_IP" == "1" ]]; then
    new_mode="0"
    mode_label="SNAT Mode (حالت استاندارد)"
  fi

  remove_tunnel_runtime "$conf"
  if grep -q '^REAL_IP=' "$conf"; then
    sed -i "s|^REAL_IP=.*|REAL_IP=\"$new_mode\"|" "$conf"
  else
    echo "REAL_IP=\"$new_mode\"" >> "$conf"
  fi

  if apply_tunnel "$conf"; then
    apply_protocol_split >/dev/null 2>&1 || true
    setup_flowtable_offload
    echo -e "${GREEN}[+] $TUN_NAME switched to ${mode_label}!${RESET}"
    print_peer_sync_command "$conf"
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
    apply_protocol_split >/dev/null 2>&1 || true
    setup_flowtable_offload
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
  setup_flowtable_offload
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

  local LOCATION="" TUN_NAME="" ECMP_LANES=""
  # shellcheck disable=SC1090
  source "$conf"
  ECMP_LANES="${ECMP_LANES:-1}"

  echo -e "${YELLOW}[*] Measuring Latency, Jitter & Packet Loss across ${ECMP_LANES}x lane(s) of $TUN_NAME...${RESET}"
  local l unsynced=0 any_ok=0
  for (( l=1; l<=ECMP_LANES; l++ )); do
    local l_dev l_peer l_m l_loss l_avg l_jit l_rest
    l_dev=$(get_lane_dev "$TUN_ID" "$l")
    if [[ "$LOCATION" == "1" ]]; then
      l_peer=$(get_lane_foreign_ip "$TUN_ID" "$l")
    else
      l_peer=$(get_lane_iran_ip "$TUN_ID" "$l")
    fi

    l_m=$(measure_tunnel_metrics "$l_dev" "$l_peer")
    l_loss="${l_m%%|*}"; l_rest="${l_m#*|}"; l_avg="${l_rest%%|*}"; l_jit="${l_rest##*|}"
    if (( l_loss < 100 )); then
      any_ok=1
      echo -e "  ${CYAN}Lane ${l} ($l_dev <-> $l_peer)${RESET} -> Ping: ${GREEN}${l_avg} ms${RESET} | Jitter: ${GREEN}${l_jit} ms${RESET} | Loss: ${GREEN}${l_loss}%${RESET}"
    else
      unsynced=1
      echo -e "  ${RED}[!] Lane ${l} ($l_dev <-> $l_peer) -> 100% Loss (سرور مقابل هنوز همگام نشده است)${RESET}"
    fi
  done

  if [[ "$any_ok" -eq 0 ]]; then
    echo -e "${RED}[!] Tunnel $TUN_NAME unreachable. Run option 8 and paste the sync command on the peer server.${RESET}"
  elif [[ "$unsynced" -eq 1 ]]; then
    echo -e "${YELLOW}[*] برخی کانال‌ها هنوز روی سرور مقابل ساخته نشده‌اند. گزینه 8 را بزنید و دستور همگام‌سازی را روی سرور مقابل اجرا کنید.${RESET}"
  fi
}

check_status() {
  local raw_notrack="OFF" wd_status="OFF" fo_status="OFF" sp_status="OFF" ft_status="OFF" wan_dev nic_info="N/A" ring_info="N/A" cpu_gov="N/A"
  iptables -w -t raw -C PREROUTING -p gre -j NOTRACK 2>/dev/null && raw_notrack="ON"
  systemctl is-active --quiet neco-watchdog.service 2>/dev/null && wd_status="ON (30s)"

  if command -v nft >/dev/null 2>&1 && nft list table inet neco_fastpath >/dev/null 2>&1; then
    ft_status="ON (nftables ingress fast-path)"
  fi

  if [[ -f "$FAILOVER_CONF" ]]; then
    local FAILOVER_ENABLED="0" PRIMARY_ID="" BACKUP_ID="" MAX_LOSS="15" MAX_PING="120" MAX_JITTER="35"
    # shellcheck disable=SC1090
    source "$FAILOVER_CONF"
    [[ "$FAILOVER_ENABLED" == "1" ]] && fo_status="ON (NECO-${PRIMARY_ID}->NECO-${BACKUP_ID}, Loss:${MAX_LOSS}%, Ping:${MAX_PING}ms, Jit:${MAX_JITTER}ms)"
  fi

  if [[ -f "$SPLIT_CONF" ]]; then
    local SPLIT_ENABLED="0" TCP_TUN_ID="" UDP_TUN_ID="" SPLIT_PORTS=""
    # shellcheck disable=SC1090
    source "$SPLIT_CONF"
    [[ "$SPLIT_ENABLED" == "1" ]] && sp_status="ON (TCP:NECO-${TCP_TUN_ID}, UDP:NECO-${UDP_TUN_ID}, Ports:${SPLIT_PORTS})"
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
      local gro_s gso_s cur_rx cur_tx
      gro_s=$(ethtool -k "$wan_dev" 2>/dev/null | awk '/generic-receive-offload:/ {print $2}')
      gso_s=$(ethtool -k "$wan_dev" 2>/dev/null | awk '/generic-segmentation-offload:/ {print $2}')
      cur_rx=$(ethtool -g "$wan_dev" 2>/dev/null | awk '/Current hardware settings:/{f=1;next} f && /^RX:/{print $2; exit}')
      cur_tx=$(ethtool -g "$wan_dev" 2>/dev/null | awk '/Current hardware settings:/{f=1;next} f && /^TX:/{print $2; exit}')
      nic_info="${wan_dev} (Qdisc: ${wan_qdisc:-n/a}, GRO: ${gro_s:-n/a}, GSO: ${gso_s:-n/a})"
      [[ -n "$cur_rx" ]] && ring_info="RX: ${cur_rx}, TX: ${cur_tx:-n/a} (IRQ Affinity: $(get_cpu_mask))"
    else
      nic_info="${wan_dev} (Qdisc: ${wan_qdisc:-n/a}, RPS/XPS active)"
    fi
  fi

  local ct_cur ct_max
  ct_cur=$(sysctl -n net.netfilter.nf_conntrack_count 2>/dev/null || echo "N/A")
  ct_max=$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null || echo "N/A")

  echo -e "\n${CYAN}--- Ultra-GRE Hardware, Kernel & Multipath Status ---${RESET}"
  echo -e "IP Forwarding:      ${GREEN}$(sysctl -n net.ipv4.ip_forward 2>/dev/null)${RESET} | ECMP L4 Hash: ${GREEN}$(sysctl -n net.ipv4.fib_multipath_hash_policy 2>/dev/null)${RESET}"
  echo -e "TCP Congestion:     ${GREEN}$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)${RESET} + ${GREEN}$(sysctl -n net.core.default_qdisc 2>/dev/null)${RESET}"
  echo -e "Initial Window:     ${GREEN}initcwnd 32 / initrwnd 32 (Fast Web & Instagram Burst)${RESET}"
  echo -e "Idle Slow-Start:    ${GREEN}OFF (0)${RESET} | Low-Latency Queue: ${GREEN}ON (16KB, mtu_probing=1)${RESET}"
  echo -e "CPU Cores / Gov:    ${GREEN}$(nproc) cores (${cpu_gov}, RPS/XPS: $(get_cpu_mask))${RESET}"
  echo -e "NIC Ring / IRQ:     ${GREEN}${ring_info}${RESET}"
  echo -e "WAN NIC Tuning:     ${GREEN}${nic_info}${RESET}"
  echo -e "Netdev Backlog:     ${GREEN}$(sysctl -n net.core.netdev_max_backlog 2>/dev/null) pkts (budget: $(sysctl -n net.core.netdev_budget 2>/dev/null))${RESET}"
  echo -e "Conntrack Table:    ${GREEN}${ct_cur} / ${ct_max} (30s cleanup, lo/GRE NOTRACK)${RESET}"
  echo -e "Flowtable Offload:  ${GREEN}${ft_status}${RESET}"
  echo -e "GRE Flags & QoS:    ${GREEN}ignore-df ON | Clean TOS | u32 SYN/ACK/DNS + fq_codel (3ms/40ms)${RESET}"
  echo -e "Auto-Heal Watchdog: ${GREEN}${wd_status}${RESET}"
  echo -e "Smart Failover:     ${GREEN}${fo_status}${RESET}"
  echo -e "TCP/UDP Split:      ${GREEN}${sp_status}${RESET}"
  echo -e "TCP Buffers:        ${YELLOW}Default OS ($(sysctl -n net.ipv4.tcp_wmem 2>/dev/null))${RESET}"
  echo ""
  echo -e "${CYAN}Active NECO GRE Interfaces:${RESET}"
  shopt -s nullglob
  local found=0
  for conf in "$CONFIG_DIR"/tun_*.conf; do
    local TUN_NAME="" REAL_IP="" ECMP_LANES=""
    # shellcheck disable=SC1090
    source "$conf"
    [[ "$REAL_IP" == "2" ]] && REAL_IP="1"
    ECMP_LANES="${ECMP_LANES:-1}"
    if ip link show "$TUN_NAME" >/dev/null 2>&1; then
      found=1
      local cur_mtu tx_q rps_val qdisc_root mode_badge="SNAT"
      [[ "${REAL_IP:-0}" == "1" ]] && mode_badge="REAL-IP"
      cur_mtu=$(ip -o link show "$TUN_NAME" | awk '{for(i=1;i<=NF;i++) if($i=="mtu") print $(i+1)}')
      tx_q=$(cat "/sys/class/net/${TUN_NAME}/tx_queue_len" 2>/dev/null || echo "N/A")
      rps_val=$(cat "/sys/class/net/${TUN_NAME}/queues/rx-0/rps_cpus" 2>/dev/null || echo "N/A")
      qdisc_root=$(tc qdisc show dev "$TUN_NAME" 2>/dev/null | awk 'NR==1{print $2}')
      echo -e "  ${YELLOW}${TUN_NAME}${RESET} [${GREEN}${mode_badge}${RESET} | ${CYAN}${ECMP_LANES}x Lanes${RESET}] -> MTU: ${GREEN}${cur_mtu}${RESET} (MSS: $((cur_mtu - 40))) | TXQ: ${GREEN}${tx_q}${RESET} | Qdisc: ${GREEN}${qdisc_root:-noqueue}${RESET} | RPS/XPS: ${GREEN}${rps_val}${RESET}"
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
  echo "1  - Add New Tunnel (Single / 4x Parallel / Real-IP)"
  echo "2  - List Tunnels, Lanes, Mode, Traffic & Status"
  echo "3  - Edit Tunnel Ports (IRAN)"
  echo "4  - Edit Tunnel MTU (Auto-MSS: MTU-40)"
  echo -e "5  - ${CYAN}Toggle Real-IP / SNAT Mode (محدودیت کاربر 3x-ui)${RESET}"
  echo "6  - Edit Parallel ECMP Lanes (تانل موازی ۱ تا ۴ کانال)"
  echo "7  - Protocol Split Routing (تفکیک ترافیک TCP و UDP بین دو تانل)"
  echo -e "8  - ${GREEN}Get One-Click Peer Sync Command (دستور نصب و تانل خودکار سرور مقابل)${RESET}"
  echo "9  - Bulk Update Server IP (IRAN / FOREIGN)"
  echo "10 - Test Saved Tunnel (Ping, Jitter & Packet Loss)"
  echo "11 - Restart / Reapply All Tunnels"
  echo -e "12 - Switch CUBIC / BBR ${YELLOW}[Active: ${ACTIVE_CC}]${RESET}"
  echo "13 - Watchdog & Latency/Jitter Smart Failover"
  echo "14 - Check Performance, Hardware NIC & Kernel Status"
  echo "15 - Delete a Tunnel"
  echo "99 - Exit"
  echo ""
  read -r -p "Select an option: " CHOICE

  case "$CHOICE" in
    0) pre_tunnel_test ;;
    1) add_tunnel ;;
    2) list_tunnels ;;
    3) edit_ports ;;
    4) edit_mtu ;;
    5) toggle_real_ip ;;
    6) edit_ecmp_lanes ;;
    7) manage_protocol_split ;;
    8) show_peer_sync_menu ;;
    9) bulk_update_ip ;;
    10) test_tunnel ;;
    11) restore_all && echo -e "${GREEN}[+] All saved tunnels reapplied with full hardware & kernel optimizations.${RESET}" ;;
    12) select_congestion_control ;;
    13) manage_watchdog ;;
    14) check_status ;;
    15) delete_tunnel ;;
    99) exit 0 ;;
    *) echo -e "${RED}[!] Invalid option.${RESET}" ;;
  esac
  echo ""
  read -r -p "Press Enter to continue..." _
done
# END OF NECO-GRE

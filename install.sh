#!/usr/bin/env bash
set -e

if [[ "$(id -u)" -ne 0 ]]; then
    echo "Please run as root (sudo -i)"
    exit 1
fi

REPO_RAW="https://raw.githubusercontent.com/mhdihmd-code/neco-gre/main"
APP_DIR="/opt/neco-gre"

echo "[*] Checking dependencies (curl, gcc, ethtool, python3)..."
if ! command -v gcc >/dev/null 2>&1 || ! command -v ethtool >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl gcc libc6-dev ethtool python3
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q curl gcc glibc-devel ethtool python3
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q curl gcc glibc-devel ethtool python3
    else
        echo "[!] Please install curl, gcc, ethtool, and python3 manually."
        exit 1
    fi
fi

# Cleanup legacy fake-upload (ratio) files if present
systemctl disable --now neco-ratio.service 2>/dev/null || true
rm -f /etc/systemd/system/neco-ratio.service \
      /etc/neco-gre/ratio.conf \
      /run/neco-ratio.stats \
      /usr/local/sbin/neco-ratio.py \
      "$APP_DIR/lib/ratio.sh" \
      "$APP_DIR/engines/neco-ratio.py"
systemctl daemon-reload 2>/dev/null || true

mkdir -p "$APP_DIR"/{bin,lib,engines} /etc/neco-gre /etc/sysctl.d /usr/local/sbin /usr/local/bin

fetch_file() {
    local rel="$1"
    if [[ -f "./${rel}" && "$(realpath "./${rel}")" != "$(realpath "${APP_DIR}/${rel}" 2>/dev/null || true)" ]]; then
        cp "./${rel}" "${APP_DIR}/${rel}"
    else
        curl -fsSL "${REPO_RAW}/${rel}" -o "${APP_DIR}/${rel}"
    fi
}

echo "[*] Fetching modular scripts & engines..."
fetch_file "bin/neco-gre"
fetch_file "lib/common.sh"
fetch_file "lib/direct.sh"
fetch_file "lib/reverse.sh"
fetch_file "engines/neco-tcp.c"
fetch_file "engines/neco-kcp.c"
fetch_file "engines/neco-stealth.c"
fetch_file "engines/neco-icmp.c"

chmod +x "$APP_DIR/bin/neco-gre"
ln -sf "$APP_DIR/bin/neco-gre" /usr/local/bin/neco-gre

echo "[*] Compiling neco-tcp (TCP-MUX & WS-MUX)..."
gcc -O2 -Wall "$APP_DIR/engines/neco-tcp.c" -o /usr/local/sbin/neco-tcp
chmod +x /usr/local/sbin/neco-tcp

echo "[*] Compiling neco-stealth (TCP-POOL & TCP-STEALTH)..."
gcc -O2 -Wall "$APP_DIR/engines/neco-stealth.c" -o /usr/local/sbin/neco-stealth
chmod +x /usr/local/sbin/neco-stealth

echo "[*] Compiling neco-icmp (Direct ICMP Layer-3)..."
gcc -O2 -Wall "$APP_DIR/engines/neco-icmp.c" -o /usr/local/sbin/neco-icmp
chmod +x /usr/local/sbin/neco-icmp

echo "[*] Compiling neco-kcp (Reverse UDP over KCP)..."
if [[ ! -f "$APP_DIR/engines/ikcp.h" || ! -f "$APP_DIR/engines/ikcp.c" ]]; then
    curl -fsSL "https://raw.githubusercontent.com/skywind3000/kcp/master/ikcp.h" -o "$APP_DIR/engines/ikcp.h"
    curl -fsSL "https://raw.githubusercontent.com/skywind3000/kcp/master/ikcp.c" -o "$APP_DIR/engines/ikcp.c"
fi
gcc -O2 -Wall "$APP_DIR/engines/neco-kcp.c" "$APP_DIR/engines/ikcp.c" -I"$APP_DIR/engines" -o /usr/local/sbin/neco-kcp
chmod +x /usr/local/sbin/neco-kcp

echo "[+] Modular installation complete! Launching neco-gre..."
exec /usr/local/bin/neco-gre

#!/bin/bash
set -e

REPO_USER="YOUR_USERNAME"
REPO_NAME="neco-gre"
BRANCH="main"
RAW_URL="https://raw.githubusercontent.com/${REPO_USER}/${REPO_NAME}/${BRANCH}/neco-gre.sh"
BIN_PATH="/usr/local/bin/neco-gre"

if [[ $EUID -ne 0 ]]; then
  echo "[!] Please run as root (e.g. curl -Ls ... | sudo bash)."
  exit 1
fi

echo "[*] Downloading NECO Multi-GRE Manager..."
curl -fsSL "$RAW_URL" -o "$BIN_PATH"
sed -i 's/\r$//' "$BIN_PATH"
chmod +x "$BIN_PATH"

echo "[+] Installed successfully! Opening menu..."
exec "$BIN_PATH" </dev/tty

#!/usr/bin/env bash
set -e

if [[ "$(id -u)" -ne 0 ]]; then
    echo "Please run as root (sudo -i)"
    exit 1
fi

echo "[*] Installing build dependencies..."
if ! command -v gcc >/dev/null 2>&1; then
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq gcc libc6-dev
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q gcc glibc-devel
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q gcc glibc-devel
    else
        echo "[!] Please install gcc manually first."
        exit 1
    fi
fi

mkdir -p /usr/local/sbin /usr/local/bin /etc/neco-gre

echo "[*] Compiling neco-relay engine..."
cat << 'RELAY_EOF' > /tmp/neco-relay.c
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/ip.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <unistd.h>

#ifndef IP_FREEBIND
#define IP_FREEBIND 15
#endif

#define PKT_DATA    0x01
#define PKT_PARITY  0x02
#define FEC_K       5
#define MAX_PAYLOAD 1500
#define RX_GROUPS   64
#define WIRE_HDR_SZ 20
#define DNS_PFX_LEN 41

static volatile sig_atomic_t running = 1, dump_flag = 0;
static uint64_t st_fou_rx = 0, st_wire_tx = 0, st_wire_rx = 0, st_wire_ok = 0, st_fou_tx = 0;
static int last_tx_err = 0;
static void on_sig(int s) { (void)s; running = 0; }
static void on_usr1(int s) { (void)s; dump_flag = 1; }

static void write_stats(uint8_t id) {
    char p[64]; snprintf(p, sizeof(p), "/run/neco-relay-%u.stats", id);
    FILE *f = fopen(p, "w");
    if (f) {
        fprintf(f, "fou_rx=%llu wire_tx=%llu wire_rx=%llu wire_valid=%llu fou_tx=%llu err=%d\n",
                (unsigned long long)st_fou_rx, (unsigned long long)st_wire_tx,
                (unsigned long long)st_wire_rx, (unsigned long long)st_wire_ok,
                (unsigned long long)st_fou_tx, last_tx_err);
        fclose(f);
    }
}

#define ROTL32(v, n) (((v) << (n)) | ((v) >> (32 - (n))))
#define QR(a, b, c, d) (a+=b, d^=a, d=ROTL32(d,16), c+=d, b^=c, b=ROTL32(b,12), a+=b, d^=a, d=ROTL32(d,8), c+=d, b^=c, b=ROTL32(b,7))

static void cc20_block(const uint32_t k[8], uint32_t ctr, const uint32_t n[3], uint8_t out[64]) {
    uint32_t s[16] = {0x61707865,0x3320646e,0x79622d32,0x6b206574,k[0],k[1],k[2],k[3],k[4],k[5],k[6],k[7],ctr,n[0],n[1],n[2]};
    uint32_t x[16]; memcpy(x, s, sizeof(x));
    for (int i = 0; i < 10; i++) {
        QR(x[0],x[4],x[8],x[12]); QR(x[1],x[5],x[9],x[13]); QR(x[2],x[6],x[10],x[14]); QR(x[3],x[7],x[11],x[15]);
        QR(x[0],x[5],x[10],x[15]); QR(x[1],x[6],x[11],x[12]); QR(x[2],x[7],x[8],x[13]); QR(x[3],x[4],x[9],x[14]);
    }
    for (int i = 0; i < 16; i++) {
        uint32_t v = x[i] + s[i];
        out[i*4]=v&0xff; out[i*4+1]=(v>>8)&0xff; out[i*4+2]=(v>>16)&0xff; out[i*4+3]=(v>>24)&0xff;
    }
}

static void derive_key(const char *pass, uint32_t k[8]) {
    memset(k, 0, 32);
    size_t len = strlen(pass);
    for (size_t i = 0; i < len; i++) ((uint8_t*)k)[i % 32] ^= (uint8_t)pass[i];
    uint32_t n[3] = {0x4e45434f, 0x47524531, (uint32_t)len};
    uint8_t b[64]; cc20_block(k, 0, n, b); memcpy(k, b, 32);
}

static void crypt_buf(const uint32_t k[8], const uint8_t h[16], uint8_t *buf, size_t len) {
    uint32_t n[3] = {
        ((uint32_t)h[4]<<24)|((uint32_t)h[5]<<16)|((uint32_t)h[6]<<8)|h[7],
        ((uint32_t)h[8]<<24)|((uint32_t)h[9]<<16)|((uint32_t)h[10]<<8)|h[11],
        ((uint32_t)h[12]<<8)|h[13]
    };
    uint8_t ks[64]; uint32_t ctr = 1;
    for (size_t off = 0; off < len; off += 64, ctr++) {
        cc20_block(k, ctr, n, ks);
        size_t c = (len - off < 64) ? (len - off) : 64;
        for (size_t i = 0; i < c; i++) buf[off + i] ^= ks[i];
    }
}

static uint32_t tag32(const uint32_t k[8], const uint8_t h[16], const uint8_t *p, size_t plen) {
    uint32_t acc0 = 0x9e3779b9, acc1 = 0x85ebca6b;
    for (int i = 0; i < 16; i++) acc0 = ROTL32(acc0 ^ h[i], 5) * 0x27d4eb2f;
    for (size_t i = 0; i < plen; i++) acc1 = ROTL32(acc1 ^ p[i], 7) + 0x165667b1;
    uint32_t n[3] = {acc0, acc1, (uint32_t)plen};
    uint8_t out[64]; cc20_block(k, 0, n, out);
    return ((uint32_t)out[0]<<24)|((uint32_t)out[1]<<16)|((uint32_t)out[2]<<8)|out[3];
}

static uint16_t csum16(const void *buf, size_t len) {
    const uint16_t *p = (const uint16_t *)buf; uint32_t s = 0;
    while (len > 1) { s += *p++; len -= 2; }
    if (len == 1) s += *(const uint8_t *)p;
    while (s >> 16) s = (s & 0xffff) + (s >> 16);
    return (uint16_t)(~s);
}

typedef struct {
    uint32_t gid; int active, rec, has_p, cnt; uint16_t plen;
    uint8_t pdata[MAX_PAYLOAD + 4], has_s[FEC_K]; uint16_t slen[FEC_K];
    uint8_t sdata[FEC_K][MAX_PAYLOAD + 4];
} fec_grp_t;
static fec_grp_t rxg[RX_GROUPS];

static void recover_fec(fec_grp_t *g, int fsock, const struct sockaddr_in *fdst) {
    if (g->rec || !g->has_p || g->cnt != FEC_K - 1) return;
    int miss = -1;
    for (int i = 0; i < FEC_K; i++) if (!g->has_s[i]) { miss = i; break; }
    if (miss < 0 || g->plen > MAX_PAYLOAD + 2) return;
    uint8_t r[MAX_PAYLOAD + 4]; memset(r, 0, sizeof(r)); memcpy(r, g->pdata, g->plen);
    for (int i = 0; i < FEC_K; i++) {
        if (i == miss) continue;
        size_t l = (size_t)g->slen[i] + 2;
        if (l > sizeof(r)) return;
        for (size_t b = 0; b < l; b++) r[b] ^= g->sdata[i][b];
    }
    uint16_t ol = ((uint16_t)r[0] << 8) | r[1];
    if (ol > 0 && ol <= MAX_PAYLOAD && (size_t)ol + 2 <= g->plen) {
        g->rec = 1;
        if (sendto(fsock, r + 2, ol, 0, (const struct sockaddr *)fdst, sizeof(*fdst)) > 0) st_fou_tx++;
    }
}

static const uint8_t dns_pfx[DNS_PFX_LEN] = {
    0x4e,0x43,0x01,0x00,0x00,0x01,0x00,0x00,0x00,0x00,0x00,0x01,
    0x03,'t','u','n',0x04,'n','e','c','o',0x03,'c','o','m',0x00,0x00,0x10,0x00,0x01,
    0x00,0x00,0x29,0x05,0xdc,0x00,0x00,0x00,0x00,0x00,0x00
};

static void send_pkt(int wsock, int mode, uint8_t id, uint16_t *iseq, const struct sockaddr_in *rem,
                     uint8_t ptype, uint8_t flags, uint8_t slot, uint32_t seq,
                     const uint8_t *pay, uint16_t plen, int enc, const uint32_t k[8]) {
    uint8_t pkt[2048]; size_t pfx = (mode==1||mode==2) ? 8 : (mode==3 ? DNS_PFX_LEN : 0);
    size_t tw = WIRE_HDR_SZ + plen;
    if (mode == 3) {
        memcpy(pkt, dns_pfx, DNS_PFX_LEN);
        pkt[0] = (seq>>8)&0xff; pkt[1] = seq&0xff; pkt[39] = (tw>>8)&0xff; pkt[40] = tw&0xff;
    }
    uint8_t *w = pkt + pfx;
    w[0]='N'; w[1]='E'; w[2]='C'; w[3]='O'; w[4]=id; w[5]=ptype; w[6]=flags; w[7]=slot;
    w[8]=(seq>>24)&0xff; w[9]=(seq>>16)&0xff; w[10]=(seq>>8)&0xff; w[11]=seq&0xff;
    w[12]=(plen>>8)&0xff; w[13]=plen&0xff; w[14]=0; w[15]=0;
    if (plen > 0) memcpy(w + WIRE_HDR_SZ, pay, plen);
    if (enc && plen > 0) crypt_buf(k, w, w + WIRE_HDR_SZ, plen);
    uint32_t t = tag32(k, w, w + WIRE_HDR_SZ, plen);
    w[16]=(t>>24)&0xff; w[17]=(t>>16)&0xff; w[18]=(t>>8)&0xff; w[19]=t&0xff;
    if (mode == 1 || mode == 2) {
        uint16_t iv = htons((uint16_t)(0x4E00 | id)), sv = htons((*iseq)++);
        pkt[0] = (mode == 1) ? 8 : 0; pkt[1] = 0; pkt[2] = 0; pkt[3] = 0;
        memcpy(pkt+4, &iv, 2); memcpy(pkt+6, &sv, 2);
        uint16_t cs = csum16(pkt, 8 + tw); memcpy(pkt+2, &cs, 2);
    }
    ssize_t s = sendto(wsock, pkt, pfx + tw, 0, (const struct sockaddr *)rem, sizeof(*rem));
    if (s > 0) {
        st_wire_tx++;
    } else if (last_tx_err == 0) {
        last_tx_err = errno;
        fprintf(stderr, "[!] sendto failed on neco-%u: %s (errno=%d)\n", id, strerror(errno), errno);
        fflush(stderr);
    }
}

int main(int argc, char **argv) {
    if (argc < 10) return 1;
    uint8_t id = (uint8_t)atoi(argv[1]);
    int mode = !strcmp(argv[2],"icmp-reply") ? 2 : (!strcmp(argv[2],"dns") ? 3 : (!strcmp(argv[2],"udp") ? 4 : 1));
    int fport = atoi(argv[5]), rport = atoi(argv[6]), fec = atoi(argv[7]), enc = atoi(argv[8]);
    uint32_t key[8]; memset(key, 0, sizeof(key)); if (enc) derive_key(argv[9], key);
    signal(SIGTERM, on_sig); signal(SIGINT, on_sig); signal(SIGUSR1, on_usr1);

    int sb = 4*1024*1024, one = 1;
    int fsock = socket(AF_INET, SOCK_DGRAM, 0);
    setsockopt(fsock, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    setsockopt(fsock, SOL_SOCKET, SO_RCVBUF, &sb, sizeof(sb));
    setsockopt(fsock, SOL_SOCKET, SO_SNDBUF, &sb, sizeof(sb));
    struct sockaddr_in rb = {.sin_family=AF_INET, .sin_addr.s_addr=htonl(INADDR_LOOPBACK), .sin_port=htons(rport)};
    if (bind(fsock, (struct sockaddr *)&rb, sizeof(rb)) < 0) { perror("bind fou"); return 1; }
    struct sockaddr_in fdst = {.sin_family=AF_INET, .sin_addr.s_addr=htonl(INADDR_LOOPBACK), .sin_port=htons(fport)};

    struct sockaddr_in wb = {.sin_family=AF_INET}, rem = {.sin_family=AF_INET};
    inet_pton(AF_INET, argv[3], &wb.sin_addr); inet_pton(AF_INET, argv[4], &rem.sin_addr);
    int wsock = (mode==1||mode==2) ? socket(AF_INET, SOCK_RAW, IPPROTO_ICMP) : socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (wsock < 0) { perror("wsock"); return 1; }
    setsockopt(wsock, IPPROTO_IP, IP_FREEBIND, &one, sizeof(one));
    setsockopt(wsock, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    setsockopt(wsock, SOL_SOCKET, SO_RCVBUF, &sb, sizeof(sb));
    setsockopt(wsock, SOL_SOCKET, SO_SNDBUF, &sb, sizeof(sb));
    if (mode == 3) { wb.sin_port = htons(53); rem.sin_port = htons(53); }
    else if (mode == 4) { uint16_t up = 17500 + id; wb.sin_port = htons(up); rem.sin_port = htons(up); }
    if (bind(wsock, (struct sockaddr *)&wb, sizeof(wb)) < 0) {
        wb.sin_addr.s_addr = htonl(INADDR_ANY);
        if (bind(wsock, (struct sockaddr *)&wb, sizeof(wb)) < 0) { perror("bind wire"); return 1; }
    }

    printf("[OK] neco-relay active on neco-%u (mode=%s, bind=%s, peer=%s, fec=%d)\n", id, argv[2], argv[3], argv[4], fec);
    fflush(stdout); write_stats(id);

    uint32_t seq = 0; uint16_t iseq = 1, tx_plen = 0; uint8_t tx_par[MAX_PAYLOAD+4], buf[2048];
    int mfd = (fsock > wsock ? fsock : wsock) + 1;
    while (running) {
        if (dump_flag) { dump_flag = 0; write_stats(id); }
        fd_set rf; FD_ZERO(&rf); FD_SET(fsock, &rf); FD_SET(wsock, &rf);
        if (select(mfd, &rf, NULL, NULL, NULL) < 0) { if (errno == EINTR) continue; break; }
        if (FD_ISSET(fsock, &rf)) {
            ssize_t n = recv(fsock, buf, sizeof(buf), 0);
            if (n > 4 && n <= MAX_PAYLOAD && ((((uint16_t)buf[2]<<8)|buf[3]) == 0x0800)) {
                st_fou_rx++; uint16_t pl = (uint16_t)n; uint8_t fl = (fec?1:0)|(enc?2:0);
                if (!fec) send_pkt(wsock, mode, id, &iseq, &rem, PKT_DATA, fl, 0, seq++, buf, pl, enc, key);
                else {
                    uint32_t gid = seq / FEC_K; uint8_t sl = seq % FEC_K;
                    send_pkt(wsock, mode, id, &iseq, &rem, PKT_DATA, fl, sl, seq++, buf, pl, enc, key);
                    if (sl == 0) { memset(tx_par, 0, sizeof(tx_par)); tx_plen = 0; }
                    uint8_t fr[MAX_PAYLOAD+4]; fr[0]=(pl>>8)&0xff; fr[1]=pl&0xff; memcpy(fr+2, buf, pl);
                    for (size_t b = 0; b < (size_t)pl+2; b++) tx_par[b] ^= fr[b];
                    if (pl+2 > tx_plen) tx_plen = pl+2;
                    if (sl == FEC_K-1) send_pkt(wsock, mode, id, &iseq, &rem, PKT_PARITY, fl, FEC_K, gid, tx_par, tx_plen, enc, key);
                }
            }
        }
        if (FD_ISSET(wsock, &rf)) {
            struct sockaddr_in src; socklen_t sl = sizeof(src);
            ssize_t n = recvfrom(wsock, buf, sizeof(buf), 0, (struct sockaddr *)&src, &sl);
            if (n <= 0 || src.sin_addr.s_addr != rem.sin_addr.s_addr) continue;
            size_t off = (mode==1||mode==2) ? (((struct iphdr*)buf)->ihl * 4 + 8) : (mode==3 ? DNS_PFX_LEN : 0);
            if ((size_t)n < off + WIRE_HDR_SZ) continue;
            uint8_t *w = buf + off; size_t wl = (size_t)n - off;
            if (w[0]!='N'||w[1]!='E'||w[2]!='C'||w[3]!='O') continue;
            st_wire_rx++; if (w[4] != id) continue;
            uint8_t pt=w[5], fl=w[6], slot=w[7];
            uint32_t rseq=((uint32_t)w[8]<<24)|((uint32_t)w[9]<<16)|((uint32_t)w[10]<<8)|w[11];
            uint16_t ol=((uint16_t)w[12]<<8)|w[13];
            uint32_t rtag=((uint32_t)w[16]<<24)|((uint32_t)w[17]<<16)|((uint32_t)w[18]<<8)|w[19];
            if (WIRE_HDR_SZ + (size_t)ol > wl || tag32(key, w, w+WIRE_HDR_SZ, ol) != rtag) continue;
            uint8_t *pay = w + WIRE_HDR_SZ;
            if ((fl&2) && ol>0) { if (!enc) continue; crypt_buf(key, w, pay, ol); } else if (!(fl&2) && enc) continue;
            st_wire_ok++;
            if (pt == PKT_DATA) {
                if (ol > 0 && ol <= MAX_PAYLOAD && sendto(fsock, pay, ol, 0, (struct sockaddr *)&fdst, sizeof(fdst)) > 0) st_fou_tx++;
                if ((fl&1) && slot < FEC_K && ol <= MAX_PAYLOAD) {
                    uint32_t gid = rseq / FEC_K; fec_grp_t *g = &rxg[gid % RX_GROUPS];
                    if (!g->active || g->gid != gid) { memset(g, 0, sizeof(*g)); g->active=1; g->gid=gid; }
                    if (!g->has_s[slot]) {
                        g->has_s[slot]=1; g->slen[slot]=ol; g->sdata[slot][0]=(ol>>8)&0xff; g->sdata[slot][1]=ol&0xff;
                        memcpy(g->sdata[slot]+2, pay, ol); g->cnt++; recover_fec(g, fsock, &fdst);
                    }
                }
            } else if (pt == PKT_PARITY) {
                fec_grp_t *g = &rxg[rseq % RX_GROUPS];
                if (!g->active || g->gid != rseq) { memset(g, 0, sizeof(*g)); g->active=1; g->gid=rseq; }
                if (!g->has_p && ol >= 2 && ol <= MAX_PAYLOAD+2) {
                    g->has_p=1; g->plen=ol; memcpy(g->pdata, pay, ol); recover_fec(g, fsock, &fdst);
                }
            }
        }
    }
    write_stats(id); close(fsock); close(wsock); return 0;
}
RELAY_EOF

gcc -O2 -Wall /tmp/neco-relay.c -o /usr/local/sbin/neco-relay
chmod +x /usr/local/sbin/neco-relay
rm -f /tmp/neco-relay.c

echo "[*] Installing neco-gre manager..."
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
RELAY_BIN="/usr/local/sbin/neco-relay"
SERVICE_FILE="/etc/systemd/system/neco-gre.service"

mkdir -p "$CONFIG_DIR"
touch "$CONFIG_FILE"

show_banner() {
    local total_tuns=0 active_tuns=0 id rest
    while IFS='|' read -r id rest; do
        [[ -z "$id" ]] && continue
        total_tuns=$((total_tuns + 1))
        ip link show "neco-${id}" >/dev/null 2>&1 && active_tuns=$((active_tuns + 1))
    done < "$CONFIG_FILE"

    echo -e "${CYAN}${BOLD}"
    echo "  ╭────────────────────────────────────────────────"
    echo "  │  ⚡ NECO GRE TUNNEL MANAGER"
    echo "  │  ${DIM}GitHub: mhdihmd-code/neco-gre${RESET}${CYAN}${BOLD}"
    echo "  ├────────────────────────────────────────────────"
    echo -e "  │  ${GREEN}● Active: ${active_tuns}/${total_tuns}${RESET}   ${DIM}|${RESET}   ${BLUE}Auto-Reboot: Enabled${RESET}${CYAN}${BOLD}"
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

get_bind_ip_for() {
    local d
    d=$(ip -4 route get "$1" 2>/dev/null | sed -n 's/.* src \([^ ]*\).*/\1/p' | head -n1)
    echo "${d:-$2}"
}

get_protected_ssh_ports() {
    local user_ssh="${1:-22}"
    local active_ssh=""
    [[ -n "${SSH_CONNECTION:-}" ]] && active_ssh=$(echo "$SSH_CONNECTION" | awk '{print $4}')
    {
        echo "22"
        echo "$user_ssh"
        [[ -n "$active_ssh" ]] && echo "$active_ssh"
        sshd -T 2>/dev/null | awk '/^port /{print $2}'
    } | grep -E '^[0-9]+$' | sort -un
}

delete_rules_by_tag() {
    local tag="$1"
    local tbl chain line del_cmd
    for tbl in raw nat filter; do
        for chain in PREROUTING INPUT OUTPUT FORWARD POSTROUTING; do
            while IFS= read -r line; do
                [[ -z "$line" ]] && continue
                del_cmd="${line/-A /-D }"
                eval "iptables -t $tbl $del_cmd" 2>/dev/null || true
            done < <(iptables -t "$tbl" -S "$chain" 2>/dev/null | grep -F "$tag" || true)
        done
    done
}

flush_peer_conntrack() {
    local ip1="$1" ip2="$2"
    if command -v conntrack >/dev/null 2>&1; then
        [[ -n "$ip1" ]] && { conntrack -D -s "$ip1" >/dev/null 2>&1 || true; conntrack -D -d "$ip1" >/dev/null 2>&1 || true; }
        [[ -n "$ip2" ]] && { conntrack -D -s "$ip2" >/dev/null 2>&1 || true; conntrack -D -d "$ip2" >/dev/null 2>&1 || true; }
        conntrack -D -p gre >/dev/null 2>&1 || true
    fi
}

stop_tunnel_runtime() {
    local id="$1"
    [[ -z "$id" ]] && return 0
    local TUN_NAME="neco-${id}"
    local octet=$(get_subnet_octet "$id")
    local FOREIGN_TUN_IP="132.168.${octet}.1"
    local TABLE_ID=$((1000 + id))
    local FOU_PORT=$((15500 + id))
    local RELAY_PORT=$((16500 + id))
    local PID_FILE="/run/neco-relay-${id}.pid"

    if [[ -f "$PID_FILE" ]]; then
        local rpid=$(cat "$PID_FILE" 2>/dev/null)
        if [[ -n "$rpid" ]]; then
            kill -9 "$rpid" 2>/dev/null || true
            while kill -0 "$rpid" 2>/dev/null; do sleep 0.05; done
        fi
        rm -f "$PID_FILE"
    fi
    pkill -9 -f "neco-relay ${id} " 2>/dev/null || true
    command -v fuser >/dev/null 2>&1 && fuser -k -9 "${RELAY_PORT}/udp" >/dev/null 2>&1 || true
    rm -f "/run/neco-relay-${id}.stats" "/var/log/neco-relay-${id}.log"

    delete_rules_by_tag "neco-tun-${id}"

    ip link del "$TUN_NAME" 2>/dev/null || true
    ip tunnel del "$TUN_NAME" 2>/dev/null || true
    ip fou del port "$FOU_PORT" 2>/dev/null || true
    ip rule del from "$FOREIGN_TUN_IP" table "$TABLE_ID" 2>/dev/null || true
    ip route flush table "$TABLE_ID" 2>/dev/null || true
}

rebuild_nat() {
    delete_rules_by_tag "neco-nat-"

    local has_iran=0 has_masq=0
    local id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass

    # Pass 1: Protect ALL tunnel transport packets FIRST
    while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass; do
        [[ -z "$id" ]] && continue
        disguise=${disguise:-none}
        if [[ "$loc" == "1" ]]; then
            has_iran=1
            if [[ "$disguise" == "none" ]]; then
                iptables -t nat -I PREROUTING 1 -s "$ip_fo" -p gre -m comment --comment "neco-nat-bypass-${id}" -j RETURN
            elif [[ "$disguise" == "icmp-request" || "$disguise" == "icmp-reply" ]]; then
                iptables -t nat -I PREROUTING 1 -s "$ip_fo" -p icmp -m comment --comment "neco-nat-bypass-${id}" -j RETURN
            elif [[ "$disguise" == "dns" ]]; then
                iptables -t nat -I PREROUTING 1 -s "$ip_fo" -p udp --dport 53 -m comment --comment "neco-nat-bypass-${id}" -j RETURN
            elif [[ "$disguise" == "udp" ]]; then
                iptables -t nat -I PREROUTING 1 -s "$ip_fo" -p udp --dport "$((17500 + id))" -m comment --comment "neco-nat-bypass-${id}" -j RETURN
            fi
        fi
    done < "$CONFIG_FILE"

    # Pass 2: Protect ALL SSH ports with RETURN
    if [[ "$has_iran" == "1" ]]; then
        local all_ssh_ports=() sp
        while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass; do
            [[ -z "$id" || "$loc" != "1" ]] && continue
            while read -r sp; do
                [[ -n "$sp" ]] && all_ssh_ports+=("$sp")
            done < <(get_protected_ssh_ports "${ssh_port:-22}")
        done < "$CONFIG_FILE"

        printf '%s\n' "${all_ssh_ports[@]}" | sort -un | while read -r sp; do
            [[ -n "$sp" ]] && iptables -t nat -A PREROUTING ! -i neco-+ -p tcp --dport "$sp" -m comment --comment "neco-nat-ssh" -j RETURN
        done
    fi

    # Pass 3: Specific-port DNAT rules
    while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass; do
        [[ -z "$id" ]] && continue
        fwd_mode=${fwd_mode:-masquerade}
        if [[ "$loc" == "1" ]]; then
            [[ "$fwd_mode" == "masquerade" ]] && has_masq=1
            if [[ "$ports" != "all" && -n "$ports" ]]; then
                local FOREIGN_TUN_IP="132.168.$(get_subnet_octet "$id").1"
                local PORT_ARR p
                IFS=',' read -ra PORT_ARR <<< "${ports// /}"
                for p in "${PORT_ARR[@]}"; do
                    [[ -z "$p" ]] && continue
                    iptables -t nat -A PREROUTING ! -i neco-+ -p tcp --dport "$p" -m comment --comment "neco-nat-dnat-${id}" -j DNAT --to-destination "$FOREIGN_TUN_IP"
                    iptables -t nat -A PREROUTING ! -i neco-+ -p udp --dport "$p" -m comment --comment "neco-nat-dnat-${id}" -j DNAT --to-destination "$FOREIGN_TUN_IP"
                done
            fi
        fi
    done < "$CONFIG_FILE"

    # Pass 4: Catch-all (ports == all) DNAT rules LAST
    while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass; do
        [[ -z "$id" ]] && continue
        if [[ "$loc" == "1" && ( "$ports" == "all" || -z "$ports" ) ]]; then
            local octet=$(get_subnet_octet "$id")
            iptables -t nat -A PREROUTING ! -i neco-+ -m comment --comment "neco-nat-all-${id}" -j DNAT --to-destination "132.168.${octet}.1"
        fi
    done < "$CONFIG_FILE"

    # Pass 5: Scoped MASQUERADE strictly on neco-+ interfaces
    if [[ "$has_iran" == "1" ]]; then
        sysctl net.ipv4.ip_forward=1 >/dev/null
        if [[ "$has_masq" == "1" ]]; then
            while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass; do
                [[ -z "$id" ]] && continue
                if [[ "$loc" == "1" && "${fwd_mode:-masquerade}" == "masquerade" ]]; then
                    iptables -t nat -A POSTROUTING -o "neco-${id}" -m comment --comment "neco-nat-masq-${id}" -j MASQUERADE
                fi
            done < "$CONFIG_FILE"
        fi
    fi
}

apply_single_tunnel() {
    local id="$1" loc="$2" IP_IRAN="$3" IP_FOREIGN="$4" fwd_mode="${5:-masquerade}" disguise="${6:-none}" fec="${7:-off}" enc_pass="${8:-off}"
    if ! [[ "$id" =~ ^[0-9]+$ ]]; then
        echo -e "${RED}  ✗ Invalid Tunnel ID: '$id'${RESET}"
        return 1
    fi

    local TUN_NAME="neco-${id}" octet=$(get_subnet_octet "$id")
    local IRAN_TUN_IP="132.168.${octet}.2" FOREIGN_TUN_IP="132.168.${octet}.1"
    local TABLE_ID=$((1000 + id)) FOU_PORT=$((15500 + id)) RELAY_PORT=$((16500 + id)) GRE_KEY=$((1000 + id))
    local TAG="neco-tun-${id}"

    stop_tunnel_runtime "$id"
    flush_peer_conntrack "$IP_IRAN" "$IP_FOREIGN"

    if [[ "$disguise" == "none" ]]; then
        local duplicate_plain=0 o_id o_loc o_ir o_fo o_dis _
        while IFS='|' read -r o_id o_loc o_ir o_fo _ _ _ o_dis _ _; do
            [[ -z "$o_id" || "$o_id" == "$id" ]] && continue
            if [[ "${o_dis:-none}" == "none" && "$o_ir" == "$IP_IRAN" && "$o_fo" == "$IP_FOREIGN" ]]; then
                duplicate_plain=1
            fi
        done < "$CONFIG_FILE"

        local key_opt=""
        [[ "$duplicate_plain" == "1" ]] && key_opt="key $GRE_KEY"

        if [[ "$loc" == "1" ]]; then
            echo -e "${CYAN}  [*] Applying IRAN plain GRE config (${TUN_NAME})...${RESET}"
            # sudo iptables -t mangle -A POSTROUTING -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1380
            # sudo ip link set dev eth0 mtu 1476
            sudo ip tunnel add "$TUN_NAME" mode gre local "$IP_IRAN" remote "$IP_FOREIGN" $key_opt ttl 255
            sudo ip link set "$TUN_NAME" up
            sudo ip addr add "${IRAN_TUN_IP}/30" dev "$TUN_NAME"
            sysctl net.ipv4.ip_forward=1 >/dev/null
        elif [[ "$loc" == "2" ]]; then
            echo -e "${CYAN}  [*] Applying FOREIGN plain GRE config (${TUN_NAME})...${RESET}"
            sudo ip tunnel add "$TUN_NAME" mode gre local "$IP_FOREIGN" remote "$IP_IRAN" $key_opt ttl 255
            sudo ip link set "$TUN_NAME" up
            sudo ip addr add "${FOREIGN_TUN_IP}/30" dev "$TUN_NAME"
            sudo iptables -A INPUT ! -i neco-+ --proto icmp -m comment --comment "$TAG" -j DROP
        fi

        sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null
        sysctl -w "net.ipv4.conf.${TUN_NAME}.rp_filter=0" >/dev/null
        iptables -I INPUT 1 -s "$IP_FOREIGN" -p gre -m comment --comment "$TAG" -j ACCEPT 2>/dev/null || true
        iptables -I INPUT 1 -s "$IP_IRAN" -p gre -m comment --comment "$TAG" -j ACCEPT 2>/dev/null || true
        iptables -I FORWARD 1 -i "$TUN_NAME" -m comment --comment "$TAG" -j ACCEPT
        iptables -I FORWARD 1 -o "$TUN_NAME" -m comment --comment "$TAG" -j ACCEPT
    else
        modprobe fou 2>/dev/null || true
        modprobe ip_gre 2>/dev/null || true
        local LOCAL_PUB="$IP_IRAN" REMOTE_PUB="$IP_FOREIGN" LOCAL_TUN_IP="$IRAN_TUN_IP"
        [[ "$loc" == "2" ]] && { LOCAL_PUB="$IP_FOREIGN"; REMOTE_PUB="$IP_IRAN"; LOCAL_TUN_IP="$FOREIGN_TUN_IP"; }
        local BIND_IP=$(get_bind_ip_for "$REMOTE_PUB" "$LOCAL_PUB")

        echo -e "${CYAN}  [*] Starting ${TUN_NAME} (Disguise: ${disguise} | FEC: ${fec})...${RESET}"
        ip fou del port "$FOU_PORT" 2>/dev/null || true
        ip fou add port "$FOU_PORT" ipproto 47 2>/dev/null || true
        if ! ip fou show 2>/dev/null | grep -q "port ${FOU_PORT} "; then
            echo -e "${RED}  ✗ Failed to register FOU port $FOU_PORT.${RESET}"
            return 1
        fi

        if ! ip link add name "$TUN_NAME" type gre local 127.0.0.1 remote 127.0.0.1 key "$GRE_KEY" ttl 255 encap fou encap-sport "$FOU_PORT" encap-dport "$RELAY_PORT"; then
            echo -e "${RED}  ✗ Failed to create FOU GRE interface $TUN_NAME.${RESET}"
            return 1
        fi

        sysctl -w "net.ipv6.conf.${TUN_NAME}.disable_ipv6=1" >/dev/null 2>&1 || true
        ip link set "$TUN_NAME" mtu 1360 txqueuelen 1000 up
        ip addr add "${LOCAL_TUN_IP}/30" dev "$TUN_NAME"

        sysctl -w net.ipv4.icmp_echo_ignore_all=0 >/dev/null
        sysctl -w net.ipv4.icmp_ratelimit=0 >/dev/null
        sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null
        sysctl -w net.ipv4.conf.lo.rp_filter=0 >/dev/null
        sysctl -w "net.ipv4.conf.${TUN_NAME}.rp_filter=0" >/dev/null

        iptables -I FORWARD 1 -i "$TUN_NAME" -m comment --comment "$TAG" -j ACCEPT
        iptables -I FORWARD 1 -o "$TUN_NAME" -m comment --comment "$TAG" -j ACCEPT

        if [[ "$disguise" == "icmp-request" ]]; then
            iptables -I INPUT 1 -s "$REMOTE_PUB" -p icmp -m comment --comment "$TAG" -j ACCEPT
            iptables -I OUTPUT 1 -d "$REMOTE_PUB" -p icmp --icmp-type echo-reply -m comment --comment "$TAG" -j DROP
            iptables -I OUTPUT 1 -d "$REMOTE_PUB" -p icmp --icmp-type echo-request -m comment --comment "$TAG" -j ACCEPT
        elif [[ "$disguise" == "icmp-reply" ]]; then
            iptables -I INPUT 1 -s "$REMOTE_PUB" -p icmp -m comment --comment "$TAG" -j ACCEPT
            iptables -I OUTPUT 1 -d "$REMOTE_PUB" -p icmp --icmp-type echo-request -m comment --comment "$TAG" -j DROP
            iptables -I OUTPUT 1 -d "$REMOTE_PUB" -p icmp --icmp-type echo-reply -m comment --comment "$TAG" -j ACCEPT
        elif [[ "$disguise" == "dns" ]]; then
            iptables -I INPUT 1 -s "$REMOTE_PUB" -p udp --dport 53 -m comment --comment "$TAG" -j ACCEPT
            iptables -I OUTPUT 1 -d "$REMOTE_PUB" -p udp --dport 53 -m comment --comment "$TAG" -j ACCEPT
        elif [[ "$disguise" == "udp" ]]; then
            local uport=$((17500 + id))
            iptables -I INPUT 1 -s "$REMOTE_PUB" -p udp --dport "$uport" -m comment --comment "$TAG" -j ACCEPT
            iptables -I OUTPUT 1 -d "$REMOTE_PUB" -p udp --dport "$uport" -m comment --comment "$TAG" -j ACCEPT
        fi

        local fec_flag=0; [[ "$fec" == "on" ]] && fec_flag=1
        local enc_flag=0 pass_arg="none"
        if [[ "$enc_pass" != "off" && -n "$enc_pass" ]]; then enc_flag=1; pass_arg="$enc_pass"; fi

        nohup "$RELAY_BIN" "$id" "$disguise" "$BIND_IP" "$REMOTE_PUB" "$FOU_PORT" "$RELAY_PORT" "$fec_flag" "$enc_flag" "$pass_arg" </dev/null >/var/log/neco-relay-${id}.log 2>&1 &
        local RPID=$!
        echo "$RPID" > "/run/neco-relay-${id}.pid"
        sleep 0.4
        if ! kill -0 "$RPID" 2>/dev/null; then
            echo -e "${RED}  ✗ neco-relay failed to start:${RESET}"
            cat "/var/log/neco-relay-${id}.log" 2>/dev/null || true
            return 1
        fi
        [[ "$loc" == "1" ]] && sysctl net.ipv4.ip_forward=1 >/dev/null
    fi

    if [[ "$loc" == "2" && "$fwd_mode" == "realip" ]]; then
        sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null
        sysctl -w "net.ipv4.conf.${TUN_NAME}.rp_filter=0" >/dev/null
        ip route replace default via "$IRAN_TUN_IP" dev "$TUN_NAME" table "$TABLE_ID"
        ip rule add from "$FOREIGN_TUN_IP" table "$TABLE_ID"
    fi
    return 0
}

list_tunnels() {
    section_header "Configured Tunnels" "لیست تانل‌های تعریف‌شده روی این سرور"
    if [[ ! -s "$CONFIG_FILE" ]]; then
        echo -e "${YELLOW}  [!] No tunnels configured yet.${RESET}"
        echo -e "${DIM}      هنوز هیچ تانلی ساخته نشده است${RESET}"
        return 1
    fi

    local id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass
    while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass; do
        [[ -z "$id" ]] && continue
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

        local fec_txt="${DIM}OFF${RESET}"
        [[ "${fec:-off}" == "on" ]] && fec_txt="${GREEN}${BOLD}ON${RESET}"

        local enc_txt="${DIM}OFF${RESET}"
        [[ -n "$enc_pass" && "$enc_pass" != "off" ]] && enc_txt="${GREEN}${BOLD}ON${RESET}"

        echo -e "  ${CYAN}╭─${RESET} ${BOLD}Tunnel #${id}${RESET} ${DIM}•${RESET} ${CYAN}neco-${id}${RESET}  ${DIM}|${RESET}  ${role_txt}  ${DIM}|${RESET}  ${state_txt}"
        echo -e "  ${CYAN}│${RESET}  ${BOLD}Server IPs :${RESET} ${ip_ir} ${DIM}⇄${RESET} ${ip_fo}"
        echo -e "  ${CYAN}│${RESET}  ${BOLD}Tunnel Net :${RESET} 132.168.${octet}.0/30  ${DIM}Local .${local_ip##*.} | Peer .${peer_ip##*.}${RESET}"
        echo -e "  ${CYAN}│${RESET}  ${BOLD}Forward    :${RESET} ${YELLOW}${fwd_mode:-masquerade}${RESET}   ${DIM}|${RESET}   ${BOLD}Ports:${RESET} ${GREEN}${ports}${RESET}"
        echo -e "  ${CYAN}│${RESET}  ${BOLD}Disguise   :${RESET} ${MAGENTA}${disguise:-none}${RESET}   ${DIM}|${RESET}   ${BOLD}FEC:${RESET} ${fec_txt}   ${DIM}|${RESET}   ${BOLD}Enc:${RESET} ${enc_txt}"
        echo -e "  ${CYAN}╰────────────────────────────────────────────────${RESET}"
    done < "$CONFIG_FILE"
    echo ""
    return 0
}

test_tunnel_health() {
    list_tunnels || return
    echo -e "${YELLOW}  ▸ Enter Tunnel ID to test connection:${RESET}"
    echo -e "${DIM}    شماره تانل مورد نظر برای تست اتصال را وارد کنید${RESET}"
    read -p "  > " TEST_ID
    grep -q "^${TEST_ID}|" "$CONFIG_FILE" || { echo -e "${RED}  ✗ Tunnel ID $TEST_ID not found.${RESET}"; return; }

    local line=$(grep "^${TEST_ID}|" "$CONFIG_FILE")
    local id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass
    IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass <<< "$line"
    fwd_mode=${fwd_mode:-masquerade}; disguise=${disguise:-none}; fec=${fec:-off}; enc_pass=${enc_pass:-off}
    local octet=$(get_subnet_octet "$id")
    local PEER_TUN_IP="132.168.${octet}.1"
    [[ "$loc" == "2" ]] && PEER_TUN_IP="132.168.${octet}.2"

    local need_start=0
    ip link show "neco-${id}" >/dev/null 2>&1 || need_start=1
    if [[ "$disguise" != "none" ]]; then
        local chk=$(cat "/run/neco-relay-${id}.pid" 2>/dev/null)
        [[ -z "$chk" ]] || ! kill -0 "$chk" 2>/dev/null && need_start=1
    fi
    if [[ "$need_start" == "1" ]]; then
        echo -e "${YELLOW}  [*] Tunnel neco-${id} was stopped. Starting now...${RESET}"
        rebuild_nat
        apply_single_tunnel "$id" "$loc" "$ip_ir" "$ip_fo" "$fwd_mode" "$disguise" "$fec" "$enc_pass"
        rebuild_nat
    fi

    section_header "Diagnostics for neco-${id}" "نتیجه تست و عیب‌یابی اتصال تانل"
    if ip link show "neco-${id}" >/dev/null 2>&1; then
        echo -e "  ${BOLD}Interface neco-${id} :${RESET} ${GREEN}● UP${RESET} ${DIM}• فعال${RESET}"
    else
        echo -e "  ${BOLD}Interface neco-${id} :${RESET} ${RED}○ DOWN${RESET} ${DIM}• غیرفعال${RESET}"
    fi

    local rpid=""
    if [[ "$disguise" != "none" ]]; then
        rpid=$(cat "/run/neco-relay-${id}.pid" 2>/dev/null)
        if [[ -n "$rpid" ]] && kill -0 "$rpid" 2>/dev/null; then
            echo -e "  ${BOLD}Relay Engine     :${RESET} ${GREEN}● RUNNING${RESET} ${DIM}• PID $rpid${RESET}"
        else
            echo -e "  ${BOLD}Relay Engine     :${RESET} ${RED}○ STOPPED${RESET}"
        fi
    fi

    echo -e "  ${DIM}Pinging peer tunnel IP ${PEER_TUN_IP}...${RESET}"
    local ok=0; ping -c 3 -W 2 "$PEER_TUN_IP" && ok=1
    if [[ "$disguise" != "none" && -n "$rpid" ]] && kill -0 "$rpid" 2>/dev/null; then
        kill -USR1 "$rpid" 2>/dev/null || true
        sleep 0.2
        if [[ -f "/run/neco-relay-${id}.stats" ]]; then
            echo -e "  ${YELLOW}${BOLD}Packet Counters  :${RESET} $(cat "/run/neco-relay-${id}.stats")"
            echo -e "  ${DIM}اگر مقدار دریافتی بیشتر از صفر باشد، پکت‌ها از سرور مقابل می‌رسند${RESET}"
        fi
    fi
    echo ""
    if [[ "$ok" == "1" ]]; then
        echo -e "  ${GREEN}${BOLD}✓ Tunnel neco-${id} is CONNECTED!${RESET}"
        echo -e "  ${DIM}ارتباط تانل بین دو سرور برقرار است${RESET}"
    else
        echo -e "  ${RED}${BOLD}✗ No ping reply from ${PEER_TUN_IP}.${RESET}"
        echo -e "  ${DIM}پاسخ پینگ دریافت نشد؛ تنظیمات دو سرور را بررسی کنید${RESET}"
    fi
}

apply_all_tunnels() {
    local id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass
    rebuild_nat
    while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass; do
        [[ -z "$id" ]] && continue
        apply_single_tunnel "$id" "$loc" "$ip_ir" "$ip_fo" "${fwd_mode:-masquerade}" "${disguise:-none}" "${fec:-off}" "${enc_pass:-off}"
    done < "$CONFIG_FILE"
    rebuild_nat
    echo -e "${GREEN}  ✓ All tunnels & services applied successfully.${RESET}"
}

restart_all_services() {
    section_header "Restart All Tunnels & Services" "ری‌استارت کامل تمام تانل‌ها، سرویس‌ها و قوانین شبکه"
    if [[ ! -s "$CONFIG_FILE" ]]; then
        echo -e "${YELLOW}  [!] No tunnels configured to restart.${RESET}"
        return
    fi

    echo -e "${CYAN}  [*] Stopping active tunnel runtimes...${RESET}"
    local id rest
    while IFS='|' read -r id rest; do
        [[ -z "$id" ]] && continue
        stop_tunnel_runtime "$id"
    done < "$CONFIG_FILE"

    echo -e "${CYAN}  [*] Re-initializing all tunnels, relay engines & NAT...${RESET}"
    apply_all_tunnels

    if command -v systemctl >/dev/null 2>&1 && [[ -f "$SERVICE_FILE" ]]; then
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable neco-gre.service >/dev/null 2>&1 || true
    fi

    echo -e "${GREEN}${BOLD}  ✓ All tunnels and services restarted successfully!${RESET}"
    echo -e "${DIM}    تمام تانل‌ها و سرویس‌ها مجدداً راه‌اندازی شدند${RESET}"
}

setup_persistence() {
    if [[ -f "$BIN_PATH" ]] && command -v systemctl >/dev/null 2>&1; then
        cat <<EOT > "$SERVICE_FILE"
[Unit]
Description=Neco GRE Tunnel Persistence Service
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$BIN_PATH --restore
RemainAfterExit=yes
KillMode=process
[Install]
WantedBy=multi-user.target
EOT
        systemctl daemon-reload >/dev/null 2>&1
        systemctl enable neco-gre.service >/dev/null 2>&1
    fi
}

pick_disguise_prompt() {
    echo ""
    echo -e "  ${BOLD}Select Disguise / Wire Protocol:${RESET}"
    echo -e "  ${DIM}انتخاب نوع پوشش ترافیک روی شبکه${RESET}"
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}None • Plain GRE${RESET}"
    echo -e "       ${DIM}سریع‌ترین حالت و کمترین پینگ بدون برنامه واسط${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}ICMP Request${RESET}"
    echo -e "       ${DIM}پوشش پینگ • پایدارترین حالت برای دور زدن محدودیت پروتکل 47${RESET}"
    echo -e "   ${CYAN}${BOLD}3${RESET} ▸ ${BOLD}ICMP Reply${RESET}"
    echo -e "       ${DIM}پوشش پاسخ پینگ • مناسب مسیرهای خاص${RESET}"
    echo -e "   ${CYAN}${BOLD}4${RESET} ▸ ${BOLD}DNS • UDP 53${RESET}"
    echo -e "       ${DIM}پوشش کوئری DNS • مناسب شرایط اضطراری${RESET}"
    echo -e "   ${CYAN}${BOLD}5${RESET} ▸ ${BOLD}UDP Direct${RESET}"
    echo -e "       ${DIM}انتقال مستقیم روی پورت UDP • سرعت بالا${RESET}"
    read -p "  Enter 1-5 [default: 1]: " D_OPT
    case "$D_OPT" in
        2) PICKED_DISGUISE="icmp-request" ;;
        3) PICKED_DISGUISE="icmp-reply" ;;
        4) PICKED_DISGUISE="dns" ;;
        5) PICKED_DISGUISE="udp" ;;
        *) PICKED_DISGUISE="none" ;;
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
        echo -e "${RED}  ✗ Invalid Tunnel ID. عدد بین 1 تا 224 وارد کنید${RESET}"; return
    fi
    if grep -q "^${TUN_ID}|" "$CONFIG_FILE"; then
        echo -e "${RED}  ✗ Tunnel ID ${TUN_ID} already exists. این شماره قبلاً ثبت شده است${RESET}"; return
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
    [[ "$LOCATION" != "1" && "$LOCATION" != "2" ]] && { echo -e "${RED}  ✗ Invalid selection.${RESET}"; return; }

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
    local FWD_MODE="masquerade"; [[ "$MODE_OPT" == "2" ]] && FWD_MODE="realip"

    pick_disguise_prompt
    local DISGUISE="$PICKED_DISGUISE" FEC="off" ENC_PASS="off"
    if [[ "$DISGUISE" != "none" ]]; then
        echo ""
        echo -e "  ${BOLD}Enable FEC?${RESET}"
        echo -e "  ${DIM}جبران پکت‌لاست برای گیم و تماس • حدود 20 درصد مصرف ترافیک بیشتر${RESET}"
        read -p "  [y/N]: " F_OPT; [[ "$F_OPT" == [yY]* ]] && FEC="on"

        echo -e "  ${BOLD}Enable Encryption?${RESET}"
        echo -e "  ${DIM}رمزنگاری لایه تانل • اگر کانفیگ شما رمزنگاری دارد N بزنید${RESET}"
        read -p "  [y/N]: " E_OPT
        if [[ "$E_OPT" == [yY]* ]]; then
            read -p "  Passphrase: " IPASS
            ENC_PASS="${IPASS//|/}"; ENC_PASS=${ENC_PASS:-off}
        fi
    fi

    local PORTS="all" SSH_PORT="22"
    local detected_ssh=$(get_protected_ssh_ports "22" | tail -n1)
    if [[ "$LOCATION" == "1" ]]; then
        echo ""
        echo -e "  ${BOLD}5) Ports to Forward:${RESET}"
        echo -e "  ${DIM}پورت‌های فوروارد مثل 443,8443 • اگر تانل دیگری دارید حتماً پورت مشخص بزنید${RESET}"
        read -p "  Ports [default: all]: " INPUT_PORTS
        PORTS=${INPUT_PORTS:-all}; PORTS=${PORTS// /}
        if [[ "$PORTS" == "all" ]]; then
            read -p "  SSH Port to keep on IRAN [default: ${detected_ssh}]: " INPUT_SSH
            SSH_PORT=${INPUT_SSH:-$detected_ssh}
        fi
    fi

    echo "${TUN_ID}|${LOCATION}|${IP_IRAN}|${IP_FOREIGN}|${PORTS}|${SSH_PORT}|${FWD_MODE}|${DISGUISE}|${FEC}|${ENC_PASS}" >> "$CONFIG_FILE"
    rebuild_nat
    apply_single_tunnel "$TUN_ID" "$LOCATION" "$IP_IRAN" "$IP_FOREIGN" "$FWD_MODE" "$DISGUISE" "$FEC" "$ENC_PASS"
    rebuild_nat
    setup_persistence
    echo -e "${GREEN}${BOLD}  ✓ Tunnel neco-${TUN_ID} created and active!${RESET}"
    echo -e "${DIM}    تانل با موفقیت ساخته و فعال شد${RESET}"
}

edit_ports() {
    list_tunnels || return
    section_header "Edit Tunnel Ports" "ویرایش پورت‌های فوروارد"
    echo -e "  ${DIM}شماره تانل مورد نظر را وارد کنید${RESET}"
    read -p "  Enter Tunnel ID: " TARGET_ID
    grep -q "^${TARGET_ID}|" "$CONFIG_FILE" || { echo -e "${RED}  ✗ Tunnel ID not found.${RESET}"; return; }

    local line=$(grep "^${TARGET_ID}|" "$CONFIG_FILE")
    local id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass
    IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass <<< "$line"
    [[ "$loc" != "1" ]] && { echo -e "${YELLOW}  [!] Port forwarding is only configured on the IRAN server.${RESET}"; return; }

    echo -e "  Current Ports for ${CYAN}neco-${id}${RESET}: ${YELLOW}${ports}${RESET}  ${DIM}SSH Port: ${ssh_port}${RESET}"
    echo ""
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Replace Ports${RESET}"
    echo -e "       ${DIM}جایگزینی کل پورت‌ها مثل 443,8443 یا 1000:2000 یا all${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}Add Port${RESET}"
    echo -e "       ${DIM}افزودن پورت جدید به لیست فعلی${RESET}"
    echo -e "   ${CYAN}${BOLD}3${RESET} ▸ ${BOLD}Remove Port${RESET}"
    echo -e "       ${DIM}حذف یک یا چند پورت از لیست فعلی${RESET}"
    echo -e "   ${CYAN}${BOLD}4${RESET} ▸ ${BOLD}Edit SSH Port${RESET}"
    echo -e "       ${DIM}تغییر پورت SSH مستثنی‌شده${RESET}"
    read -p "  Select option [1-4]: " P_OPT
    case "$P_OPT" in
        1) read -p "  New ports: " NP; [[ -n "${NP// /}" ]] && ports="${NP// /}" ;;
        2) read -p "  Port to add: " AP; AP=${AP// /}; [[ -n "$AP" ]] && { [[ "$ports" == "all" ]] && ports="$AP" || ports="${ports},${AP}"; } ;;
        3) read -p "  Port to remove: " RP; RP=${RP// /}; local CA RA u=() c r x; IFS=',' read -ra CA <<< "$ports"; IFS=',' read -ra RA <<< "$RP"
           for c in "${CA[@]}"; do r=0; for x in "${RA[@]}"; do [[ "$c" == "$x" ]] && r=1; done; [[ "$r" == "0" ]] && u+=("$c"); done
           [[ ${#u[@]} -eq 0 ]] && ports="all" || ports=$(IFS=','; echo "${u[*]}") ;;
        4) read -p "  New SSH port: " NS; [[ -n "$NS" ]] && ssh_port="$NS" ;;
        *) return ;;
    esac

    local TMP=$(mktemp) c_id c_loc c_ir c_fo c_p c_s c_m c_d c_f c_e
    while IFS='|' read -r c_id c_loc c_ir c_fo c_p c_s c_m c_d c_f c_e; do
        [[ -z "$c_id" ]] && continue
        [[ "$c_id" == "$TARGET_ID" ]] && echo "${c_id}|${c_loc}|${c_ir}|${c_fo}|${ports}|${ssh_port}|${c_m:-masquerade}|${c_d:-none}|${c_f:-off}|${c_e:-off}" >> "$TMP" \
            || echo "${c_id}|${c_loc}|${c_ir}|${c_fo}|${c_p}|${c_s}|${c_m:-masquerade}|${c_d:-none}|${c_f:-off}|${c_e:-off}" >> "$TMP"
    done < "$CONFIG_FILE"; mv "$TMP" "$CONFIG_FILE"
    rebuild_nat
    echo -e "${GREEN}  ✓ Ports updated for neco-${TARGET_ID} -> ${ports}${RESET}"
}

edit_forward_mode() {
    list_tunnels || return
    section_header "Edit Forward Mode" "تغییر حالت ارسال آی‌پی کاربر"
    echo -e "  ${DIM}شماره تانل یا عبارت all را وارد کنید${RESET}"
    read -p "  Enter Tunnel ID or all: " TARGET_ID
    [[ "$TARGET_ID" != "all" ]] && ! grep -q "^${TARGET_ID}|" "$CONFIG_FILE" && { echo -e "${RED}  ✗ Not found.${RESET}"; return; }

    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Masquerade${RESET}"
    echo -e "       ${DIM}حالت استاندارد و پیش‌فرض${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}Real IP${RESET}"
    echo -e "       ${DIM}انتقال آی‌پی واقعی کاربر • باید در هر دو سرور تنظیم شود${RESET}"
    read -p "  Select 1 or 2: " M_OPT
    local NM=""; [[ "$M_OPT" == "1" ]] && NM="masquerade"; [[ "$M_OPT" == "2" ]] && NM="realip"; [[ -z "$NM" ]] && return

    local TMP=$(mktemp) c_id c_loc c_ir c_fo c_p c_s c_m c_d c_f c_e
    while IFS='|' read -r c_id c_loc c_ir c_fo c_p c_s c_m c_d c_f c_e; do
        [[ -z "$c_id" ]] && continue
        [[ "$TARGET_ID" == "all" || "$c_id" == "$TARGET_ID" ]] && echo "${c_id}|${c_loc}|${c_ir}|${c_fo}|${c_p}|${c_s}|${NM}|${c_d:-none}|${c_f:-off}|${c_e:-off}" >> "$TMP" \
            || echo "${c_id}|${c_loc}|${c_ir}|${c_fo}|${c_p}|${c_s}|${c_m:-masquerade}|${c_d:-none}|${c_f:-off}|${c_e:-off}" >> "$TMP"
    done < "$CONFIG_FILE"; mv "$TMP" "$CONFIG_FILE"

    if [[ "$TARGET_ID" == "all" ]]; then
        apply_all_tunnels
    else
        local id loc ir fo p s m d f e
        IFS='|' read -r id loc ir fo p s m d f e <<< "$(grep "^${TARGET_ID}|" "$CONFIG_FILE")"
        rebuild_nat
        apply_single_tunnel "$id" "$loc" "$ir" "$fo" "$m" "$d" "$f" "$e"
        rebuild_nat
    fi
    echo -e "${GREEN}  ✓ Forward mode updated to ${NM}.${RESET}"
}

edit_disguise_fec_enc() {
    list_tunnels || return
    section_header "Disguise / FEC / Encryption" "تنظیمات پوشش ترافیک، جبران پکت‌لاست و رمزنگاری"
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Toggle FEC${RESET}"
    echo -e "       ${DIM}روشن یا خاموش کردن جبران پکت‌لاست${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}Change Disguise${RESET}"
    echo -e "       ${DIM}تغییر نوع پوشش ترافیک روی شبکه${RESET}"
    echo -e "   ${CYAN}${BOLD}3${RESET} ▸ ${BOLD}Toggle Encryption${RESET}"
    echo -e "       ${DIM}روشن یا خاموش کردن رمزنگاری تانل${RESET}"
    echo -e "   ${CYAN}${BOLD}4${RESET} ▸ ${BOLD}View Relay Logs${RESET}"
    echo -e "       ${DIM}مشاهده لاگ موتور انتقال${RESET}"
    read -p "  Select option [1-4]: " OPT
    if [[ "$OPT" == "4" ]]; then
        read -p "  Enter Tunnel ID: " LID
        tail -n 20 "/var/log/neco-relay-${LID}.log" 2>/dev/null || echo -e "${YELLOW}  [!] No relay log found.${RESET}"
        return
    fi

    echo -e "  ${DIM}شماره تانل یا عبارت all را وارد کنید${RESET}"
    read -p "  Enter Tunnel ID or all: " TARGET_ID
    [[ "$TARGET_ID" != "all" ]] && ! grep -q "^${TARGET_ID}|" "$CONFIG_FILE" && { echo -e "${RED}  ✗ Not found.${RESET}"; return; }

    local TMP=$(mktemp) id loc ir fo p s m d f e
    case "$OPT" in
        1)
            echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}FEC ON${RESET}  ${DIM}• فعال‌سازی جبران پکت‌لاست${RESET}"
            echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}FEC OFF${RESET} ${DIM}• غیرفعال‌سازی و کمترین مصرف ترافیک${RESET}"
            read -p "  Select [1-2]: " FC
            local NF=""; [[ "$FC" == "1" ]] && NF="on"; [[ "$FC" == "2" ]] && NF="off"; [[ -z "$NF" ]] && { rm -f "$TMP"; return; }
            while IFS='|' read -r id loc ir fo p s m d f e; do
                [[ -z "$id" ]] && continue; d=${d:-none}
                if [[ "$TARGET_ID" == "all" || "$id" == "$TARGET_ID" ]]; then
                    [[ "$d" == "none" && "$NF" == "on" ]] && d="icmp-request"
                    echo "${id}|${loc}|${ir}|${fo}|${p}|${s}|${m:-masquerade}|${d}|${NF}|${e:-off}" >> "$TMP"
                else echo "${id}|${loc}|${ir}|${fo}|${p}|${s}|${m:-masquerade}|${d}|${f:-off}|${e:-off}" >> "$TMP"; fi
            done < "$CONFIG_FILE" ;;
        2)
            pick_disguise_prompt; local ND="$PICKED_DISGUISE"
            while IFS='|' read -r id loc ir fo p s m d f e; do
                [[ -z "$id" ]] && continue; f=${f:-off}; e=${e:-off}
                if [[ "$TARGET_ID" == "all" || "$id" == "$TARGET_ID" ]]; then
                    [[ "$ND" == "none" ]] && { f="off"; e="off"; }
                    echo "${id}|${loc}|${ir}|${fo}|${p}|${s}|${m:-masquerade}|${ND}|${f}|${e}" >> "$TMP"
                else echo "${id}|${loc}|${ir}|${fo}|${p}|${s}|${m:-masquerade}|${d:-none}|${f}|${e}" >> "$TMP"; fi
            done < "$CONFIG_FILE" ;;
        3)
            echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Encryption ON${RESET}  ${DIM}• فعال‌سازی رمزنگاری با عبارت عبور${RESET}"
            echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}Encryption OFF${RESET} ${DIM}• خاموش کردن رمزنگاری${RESET}"
            read -p "  Select [1-2]: " EC
            local NE="off"; [[ "$EC" == "1" ]] && { read -p "  Passphrase: " EP; NE="${EP//|/}"; [[ -z "$NE" ]] && { rm -f "$TMP"; return; }; }
            while IFS='|' read -r id loc ir fo p s m d f e; do
                [[ -z "$id" ]] && continue; d=${d:-none}
                if [[ "$TARGET_ID" == "all" || "$id" == "$TARGET_ID" ]]; then
                    [[ "$d" == "none" && "$NE" != "off" ]] && d="icmp-request"
                    echo "${id}|${loc}|${ir}|${fo}|${p}|${s}|${m:-masquerade}|${d}|${f:-off}|${NE}" >> "$TMP"
                else echo "${id}|${loc}|${ir}|${fo}|${p}|${s}|${m:-masquerade}|${d}|${f:-off}|${e:-off}" >> "$TMP"; fi
            done < "$CONFIG_FILE" ;;
        *) rm -f "$TMP"; return ;;
    esac
    mv "$TMP" "$CONFIG_FILE"
    if [[ "$TARGET_ID" == "all" ]]; then
        apply_all_tunnels
    else
        IFS='|' read -r id loc ir fo p s m d f e <<< "$(grep "^${TARGET_ID}|" "$CONFIG_FILE")"
        rebuild_nat
        apply_single_tunnel "$id" "$loc" "$ir" "$fo" "$m" "$d" "$f" "$e"
        rebuild_nat
    fi
    echo -e "${GREEN}  ✓ Settings updated and applied.${RESET}"
}

bulk_update() {
    list_tunnels || return
    section_header "Bulk Update IPs" "تغییر سریع آی‌پی سرور ایران یا خارج"
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Change IRAN IP${RESET}    ${DIM}• تغییر آی‌پی سرور ایران${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}Change FOREIGN IP${RESET} ${DIM}• تغییر آی‌پی سرور خارج${RESET}"
    read -p "  Select [1-2]: " B_OPT
    [[ "$B_OPT" != "1" && "$B_OPT" != "2" ]] && return
    echo -e "  ${DIM}شماره تانل یا عبارت all را وارد کنید${RESET}"
    read -p "  Enter Tunnel ID or all: " TARGET_ID
    [[ "$TARGET_ID" != "all" ]] && ! grep -q "^${TARGET_ID}|" "$CONFIG_FILE" && { echo -e "${RED}  ✗ Not found.${RESET}"; return; }
    read -p "  Enter NEW IP: " NEW_IP; NEW_IP=${NEW_IP// /}; [[ -z "$NEW_IP" ]] && return

    local TMP=$(mktemp) id loc ir fo p s m d f e
    while IFS='|' read -r id loc ir fo p s m d f e; do
        [[ -z "$id" ]] && continue
        if [[ "$TARGET_ID" == "all" || "$id" == "$TARGET_ID" ]]; then
            [[ "$B_OPT" == "1" ]] && ir="$NEW_IP" || fo="$NEW_IP"
        fi
        echo "${id}|${loc}|${ir}|${fo}|${p}|${s}|${m:-masquerade}|${d:-none}|${f:-off}|${e:-off}" >> "$TMP"
    done < "$CONFIG_FILE"; mv "$TMP" "$CONFIG_FILE"
    if [[ "$TARGET_ID" == "all" ]]; then
        apply_all_tunnels
    else
        IFS='|' read -r id loc ir fo p s m d f e <<< "$(grep "^${TARGET_ID}|" "$CONFIG_FILE")"
        rebuild_nat
        apply_single_tunnel "$id" "$loc" "$ir" "$fo" "$m" "$d" "$f" "$e"
        rebuild_nat
    fi
    echo -e "${GREEN}  ✓ IP updated to ${NEW_IP} and applied.${RESET}"
}

delete_tunnel() {
    list_tunnels || return
    section_header "Delete Tunnel" "حذف تانل"
    echo -e "  ${DIM}شماره تانل یا عبارت all را وارد کنید${RESET}"
    read -p "  Enter Tunnel ID or all: " DEL_ID
    if [[ "$DEL_ID" == "all" ]]; then
        local id rest
        while IFS='|' read -r id rest; do [[ -n "$id" ]] && stop_tunnel_runtime "$id"; done < "$CONFIG_FILE"
        > "$CONFIG_FILE"; rebuild_nat; echo -e "${GREEN}  ✓ All tunnels deleted.${RESET}"
    else
        grep -q "^${DEL_ID}|" "$CONFIG_FILE" || { echo -e "${RED}  ✗ Not found.${RESET}"; return; }
        stop_tunnel_runtime "$DEL_ID"
        grep -v "^${DEL_ID}|" "$CONFIG_FILE" > "${CONFIG_FILE}.tmp" && mv "${CONFIG_FILE}.tmp" "$CONFIG_FILE"
        rebuild_nat; echo -e "${GREEN}  ✓ Tunnel neco-${DEL_ID} deleted.${RESET}"
    fi
}

[[ "$1" == "--restore" ]] && { apply_all_tunnels; exit 0; }
setup_persistence

while true; do
    show_banner
    echo -e "   ${CYAN}${BOLD}1${RESET} ▸ ${BOLD}Add New Tunnel${RESET}"
    echo -e "       ${DIM}ساخت تانل جدید برای سرور ایران یا خارج${RESET}"
    echo -e "   ${CYAN}${BOLD}2${RESET} ▸ ${BOLD}Edit Tunnel Ports${RESET}"
    echo -e "       ${DIM}مدیریت و تغییر پورت‌های فوروارد${RESET}"
    echo -e "   ${CYAN}${BOLD}3${RESET} ▸ ${BOLD}Edit Forward Mode${RESET}"
    echo -e "       ${DIM}تغییر حالت استاندارد یا ارسال آی‌پی واقعی کاربر${RESET}"
    echo -e "   ${CYAN}${BOLD}4${RESET} ▸ ${BOLD}Disguise / FEC / Enc${RESET}"
    echo -e "       ${DIM}تغییر پوشش ترافیک و روشن یا خاموش کردن جبران پکت‌لاست${RESET}"
    echo -e "   ${CYAN}${BOLD}5${RESET} ▸ ${BOLD}Bulk Update IPs${RESET}"
    echo -e "       ${DIM}تغییر سریع آی‌پی سرور ایران یا خارج${RESET}"
    echo -e "   ${CYAN}${BOLD}6${RESET} ▸ ${BOLD}List Tunnels${RESET}"
    echo -e "       ${DIM}نمایش وضعیت و مشخصات کامل تانل‌ها${RESET}"
    echo -e "   ${CYAN}${BOLD}7${RESET} ▸ ${BOLD}Test & Diagnostics${RESET}"
    echo -e "       ${DIM}تست پینگ، سلامت اتصال و شمارنده پکت‌ها${RESET}"
    echo -e "   ${YELLOW}${BOLD}8${RESET} ▸ ${BOLD}Restart All Services${RESET}"
    echo -e "       ${DIM}ری‌استارت کامل تمام تانل‌ها، سرویس‌ها و قوانین شبکه${RESET}"
    echo -e "   ${RED}${BOLD}9${RESET} ▸ ${BOLD}Delete Tunnel${RESET}"
    echo -e "       ${DIM}حذف تکی یا همگانی تانل‌ها${RESET}"
    echo -e "   ${DIM}${BOLD}0${RESET} ▸ ${DIM}Exit • خروج از برنامه${RESET}"
    echo -e "${DIM}  ────────────────────────────────────────────────${RESET}"
    echo -e "  ${DIM}گزینه مورد نظر را وارد کنید${RESET}"
    read -p "  Select an option: " CHOICE
    case "$CHOICE" in
        1) add_tunnel ;;
        2) edit_ports ;;
        3) edit_forward_mode ;;
        4) edit_disguise_fec_enc ;;
        5) bulk_update ;;
        6) list_tunnels ;;
        7) test_tunnel_health ;;
        8) restart_all_services ;;
        9) delete_tunnel ;;
        0) exit 0 ;;
        *) echo -e "${RED}  ✗ Invalid selection. عدد بین 0 تا 9 وارد کنید${RESET}" ;;
    esac
    echo ""
done
SCRIPT_EOF

chmod +x /usr/local/bin/neco-gre
echo "[+] Installation complete! Launching neco-gre..."
exec /usr/local/bin/neco-gre

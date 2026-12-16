#!/bin/bash

CYAN=$(tput setaf 6)
YELLOW=$(tput setaf 3)
GREEN=$(tput setaf 2)
RED=$(tput setaf 1)
RESET=$(tput sgr0)

CONFIG_DIR="/etc/neco-gre"
CONFIG_FILE="$CONFIG_DIR/tunnels.conf"
BIN_PATH="/usr/local/bin/neco-gre"
RELAY_BIN="/usr/local/sbin/neco-relay"
SERVICE_FILE="/etc/systemd/system/neco-gre.service"

mkdir -p "$CONFIG_DIR"
touch "$CONFIG_FILE"

show_banner() {
    echo -e "${CYAN}"
    echo "===================================="
    echo "   GitHub: neco"
    echo "   GRE Tunnel Setup Script"
    echo "===================================="
    echo -e "${RESET}"
}

get_subnet_octet() {
    local id=$1
    echo $((29 + id))
}

ensure_relay_binary() {
    if [[ -x "$RELAY_BIN" ]]; then
        return 0
    fi

    echo -e "${YELLOW}[*] Building neco-relay engine (one-time setup)...${RESET}"
    if ! command -v gcc >/dev/null 2>&1; then
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq gcc libc6-dev
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y -q gcc glibc-devel
        elif command -v yum >/dev/null 2>&1; then
            yum install -y -q gcc glibc-devel
        else
            echo -e "${RED}[!] gcc is required for disguise/FEC mode. Please install gcc first.${RESET}"
            return 1
        fi
    fi

    local TMP_C
    TMP_C=$(mktemp /tmp/neco-relay-XXXXXX.c)

    cat << 'EOF' > "$TMP_C"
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

#define PKT_DATA    0x01
#define PKT_PARITY  0x02
#define FEC_K       5
#define MAX_PAYLOAD 1500
#define RX_GROUPS   64
#define WIRE_HDR_SZ 20

static volatile sig_atomic_t running = 1;
static void handle_sig(int sig) { (void)sig; running = 0; }

/* Minimal self-contained SHA-256 for key derivation, stream encryption, and integrity tag */
typedef struct {
    uint32_t state[8];
    uint64_t bitlen;
    uint8_t data[64];
    size_t datalen;
} sha256_ctx;

static const uint32_t k256[64] = {
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
};

#define ROTR(a,b) (((a) >> (b)) | ((a) << (32 - (b))))
#define CH(x,y,z) (((x) & (y)) ^ (~(x) & (z)))
#define MAJ(x,y,z) (((x) & (y)) ^ ((x) & (z)) ^ ((y) & (z)))
#define EP0(x) (ROTR(x,2) ^ ROTR(x,13) ^ ROTR(x,22))
#define EP1(x) (ROTR(x,6) ^ ROTR(x,11) ^ ROTR(x,25))
#define SIG0(x) (ROTR(x,7) ^ ROTR(x,18) ^ ((x) >> 3))
#define SIG1(x) (ROTR(x,17) ^ ROTR(x,19) ^ ((x) >> 10))

static void sha256_transform(sha256_ctx *ctx, const uint8_t data[]) {
    uint32_t a, b, c, d, e, f, g, h, i, j, t1, t2, m[64];
    for (i = 0, j = 0; i < 16; ++i, j += 4)
        m[i] = ((uint32_t)data[j] << 24) | ((uint32_t)data[j+1] << 16) | ((uint32_t)data[j+2] << 8) | data[j+3];
    for (; i < 64; ++i)
        m[i] = SIG1(m[i-2]) + m[i-7] + SIG0(m[i-15]) + m[i-16];
    a = ctx->state[0]; b = ctx->state[1]; c = ctx->state[2]; d = ctx->state[3];
    e = ctx->state[4]; f = ctx->state[5]; g = ctx->state[6]; h = ctx->state[7];
    for (i = 0; i < 64; ++i) {
        t1 = h + EP1(e) + CH(e,f,g) + k256[i] + m[i];
        t2 = EP0(a) + MAJ(a,b,c);
        h = g; g = f; f = e; e = d + t1;
        d = c; c = b; b = a; a = t1 + t2;
    }
    ctx->state[0] += a; ctx->state[1] += b; ctx->state[2] += c; ctx->state[3] += d;
    ctx->state[4] += e; ctx->state[5] += f; ctx->state[6] += g; ctx->state[7] += h;
}

static void sha256_init(sha256_ctx *ctx) {
    ctx->datalen = 0; ctx->bitlen = 0;
    ctx->state[0] = 0x6a09e667; ctx->state[1] = 0xbb67ae85;
    ctx->state[2] = 0x3c6ef372; ctx->state[3] = 0xa54ff53a;
    ctx->state[4] = 0x510e527f; ctx->state[5] = 0x9b05688c;
    ctx->state[6] = 0x1f83d9ab; ctx->state[7] = 0x5be0cd19;
}

static void sha256_update(sha256_ctx *ctx, const uint8_t *data, size_t len) {
    for (size_t i = 0; i < len; ++i) {
        ctx->data[ctx->datalen++] = data[i];
        if (ctx->datalen == 64) {
            sha256_transform(ctx, ctx->data);
            ctx->bitlen += 512;
            ctx->datalen = 0;
        }
    }
}

static void sha256_final(sha256_ctx *ctx, uint8_t hash[32]) {
    size_t i = ctx->datalen;
    ctx->data[i++] = 0x80;
    if (i > 56) {
        while (i < 64) ctx->data[i++] = 0x00;
        sha256_transform(ctx, ctx->data);
        i = 0;
    }
    while (i < 56) ctx->data[i++] = 0x00;
    ctx->bitlen += ctx->datalen * 8;
    for (int j = 0; j < 8; ++j)
        ctx->data[56 + j] = (ctx->bitlen >> ((7 - j) * 8)) & 0xff;
    sha256_transform(ctx, ctx->data);
    for (int j = 0; j < 4; ++j) {
        for (int k = 0; k < 8; ++k)
            hash[k * 4 + j] = (ctx->state[k] >> (24 - j * 8)) & 0xff;
    }
}

static void derive_key(const char *pass, uint8_t key[32]) {
    sha256_ctx ctx;
    sha256_init(&ctx);
    const char *salt = "neco-gre-relay-v1:";
    sha256_update(&ctx, (const uint8_t *)salt, strlen(salt));
    sha256_update(&ctx, (const uint8_t *)pass, strlen(pass));
    sha256_final(&ctx, key);
}

static void crypt_payload(const uint8_t key[32], const uint8_t hdr16[16], uint8_t *buf, size_t len) {
    uint8_t stream[32];
    uint32_t ctr = 0;
    for (size_t off = 0; off < len; off += 32, ctr++) {
        sha256_ctx ctx;
        uint8_t cbe[4] = { (ctr >> 24) & 0xff, (ctr >> 16) & 0xff, (ctr >> 8) & 0xff, ctr & 0xff };
        sha256_init(&ctx);
        sha256_update(&ctx, key, 32);
        sha256_update(&ctx, hdr16, 16);
        sha256_update(&ctx, cbe, 4);
        sha256_final(&ctx, stream);
        size_t chunk = (len - off < 32) ? (len - off) : 32;
        for (size_t i = 0; i < chunk; ++i) buf[off + i] ^= stream[i];
    }
}

static uint32_t compute_tag32(const uint8_t key[32], const uint8_t hdr16[16], const uint8_t *payload, size_t plen) {
    sha256_ctx ctx;
    uint8_t mac[32];
    sha256_init(&ctx);
    sha256_update(&ctx, key, 32);
    sha256_update(&ctx, hdr16, 16);
    if (plen > 0) sha256_update(&ctx, payload, plen);
    sha256_final(&ctx, mac);
    return ((uint32_t)mac[0] << 24) | ((uint32_t)mac[1] << 16) | ((uint32_t)mac[2] << 8) | mac[3];
}

static uint16_t inet_checksum(const void *buf, size_t len) {
    const uint16_t *p = (const uint16_t *)buf;
    uint32_t sum = 0;
    while (len > 1) { sum += *p++; len -= 2; }
    if (len == 1) sum += *(const uint8_t *)p;
    while (sum >> 16) sum = (sum & 0xffff) + (sum >> 16);
    return (uint16_t)(~sum);
}

typedef struct {
    uint32_t group_id;
    int active;
    int recovered;
    int have_parity;
    int received_count;
    uint16_t parity_len;
    uint8_t parity_data[MAX_PAYLOAD + 4];
    uint8_t have_slot[FEC_K];
    uint16_t slot_len[FEC_K];
    uint8_t slot_data[FEC_K][MAX_PAYLOAD + 4];
} fec_group_t;

static fec_group_t rx_groups[RX_GROUPS];

static void try_recover_group(fec_group_t *g, int fou_sock, const struct sockaddr_in *fou_dst) {
    if (g->recovered || !g->have_parity || g->received_count != FEC_K - 1) return;
    int miss = -1;
    for (int i = 0; i < FEC_K; ++i) {
        if (!g->have_slot[i]) { miss = i; break; }
    }
    if (miss < 0) return;

    uint8_t rec[MAX_PAYLOAD + 4];
    memset(rec, 0, sizeof(rec));
    if (g->parity_len > MAX_PAYLOAD + 2) return;
    memcpy(rec, g->parity_data, g->parity_len);

    for (int i = 0; i < FEC_K; ++i) {
        if (i == miss) continue;
        size_t slen = (size_t)g->slot_len[i] + 2;
        if (slen > sizeof(rec)) return;
        for (size_t b = 0; b < slen; ++b) rec[b] ^= g->slot_data[i][b];
    }

    uint16_t orig_len = ((uint16_t)rec[0] << 8) | rec[1];
    if (orig_len > 0 && orig_len <= MAX_PAYLOAD && (size_t)orig_len + 2 <= g->parity_len) {
        g->recovered = 1;
        sendto(fou_sock, rec + 2, orig_len, 0, (const struct sockaddr *)fou_dst, sizeof(*fou_dst));
    }
}

/* 29-byte DNS header + QNAME("tun.neco.com") QTYPE=TXT QCLASS=IN */
static const uint8_t dns_prefix[29] = {
    0x4e, 0x43, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01,
    0x03, 't', 'u', 'n', 0x04, 'n', 'e', 'c', 'o', 0x03, 'c', 'o', 'm', 0x00,
    0x00, 0x10, 0x00
};

static int send_wire_packet(int wire_sock, int mode, uint8_t tun_id, uint16_t *icmp_seq,
                            const struct sockaddr_in *remote_addr,
                            uint8_t pkt_type, uint8_t flags, uint8_t slot,
                            uint32_t seq, const uint8_t *payload, uint16_t plen,
                            int enc_on, const uint8_t key[32]) {
    uint8_t pkt[2048];
    uint8_t *wire;
    size_t prefix_len = 0;

    if (mode == 1 || mode == 2) {
        prefix_len = 8; /* ICMP header */
    } else {
        prefix_len = 29; /* DNS header */
        memcpy(pkt, dns_prefix, 29);
        pkt[0] = (uint8_t)(seq >> 8);
        pkt[1] = (uint8_t)(seq & 0xff);
        pkt[28] = 0x01;
    }

    wire = pkt + prefix_len;
    wire[0] = 'N'; wire[1] = 'E'; wire[2] = 'C'; wire[3] = 'O';
    wire[4] = tun_id;
    wire[5] = pkt_type;
    wire[6] = flags;
    wire[7] = slot;
    wire[8]  = (seq >> 24) & 0xff;
    wire[9]  = (seq >> 16) & 0xff;
    wire[10] = (seq >> 8) & 0xff;
    wire[11] = seq & 0xff;
    wire[12] = (plen >> 8) & 0xff;
    wire[13] = plen & 0xff;
    wire[14] = 0;
    wire[15] = 0;

    if (plen > 0) memcpy(wire + WIRE_HDR_SZ, payload, plen);
    if (enc_on && plen > 0) crypt_payload(key, wire, wire + WIRE_HDR_SZ, plen);

    uint32_t tag = compute_tag32(key, wire, wire + WIRE_HDR_SZ, plen);
    wire[16] = (tag >> 24) & 0xff;
    wire[17] = (tag >> 16) & 0xff;
    wire[18] = (tag >> 8) & 0xff;
    wire[19] = tag & 0xff;

    size_t total_wire = WIRE_HDR_SZ + plen;

    if (mode == 1 || mode == 2) {
        uint16_t id_val = htons((uint16_t)(0x4E00 | tun_id));
        uint16_t sq_val = htons((*icmp_seq)++);
        pkt[0] = (mode == 1) ? 8 : 0; /* 8 = Echo Request, 0 = Echo Reply */
        pkt[1] = 0;
        pkt[2] = 0; pkt[3] = 0;
        memcpy(pkt + 4, &id_val, 2);
        memcpy(pkt + 6, &sq_val, 2);
        uint16_t csum = inet_checksum(pkt, 8 + total_wire);
        memcpy(pkt + 2, &csum, 2);
    }

    return (int)sendto(wire_sock, pkt, prefix_len + total_wire, 0,
                       (const struct sockaddr *)remote_addr, sizeof(*remote_addr));
}

int main(int argc, char **argv) {
    if (argc < 10) {
        fprintf(stderr, "Usage: %s <tun_id> <disguise> <local_pub> <remote_pub> <fou_port> <relay_port> <fec_on> <enc_on> <pass>\n", argv[0]);
        return 1;
    }

    uint8_t tun_id = (uint8_t)atoi(argv[1]);
    const char *disguise = argv[2];
    const char *local_pub = argv[3];
    const char *remote_pub = argv[4];
    int fou_port = atoi(argv[5]);
    int relay_port = atoi(argv[6]);
    int fec_on = atoi(argv[7]);
    int enc_on = atoi(argv[8]);
    const char *pass = argv[9];

    int mode = 1; /* 1=icmp-request, 2=icmp-reply, 3=dns */
    if (strcmp(disguise, "icmp-reply") == 0) mode = 2;
    else if (strcmp(disguise, "dns") == 0) mode = 3;

    uint8_t key[32];
    memset(key, 0, sizeof(key));
    if (enc_on) derive_key(pass, key);

    signal(SIGTERM, handle_sig);
    signal(SIGINT, handle_sig);

    int fou_sock = socket(AF_INET, SOCK_DGRAM, 0);
    if (fou_sock < 0) { perror("fou_sock"); return 1; }

    struct sockaddr_in relay_bind;
    memset(&relay_bind, 0, sizeof(relay_bind));
    relay_bind.sin_family = AF_INET;
    relay_bind.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    relay_bind.sin_port = htons((uint16_t)relay_port);
    if (bind(fou_sock, (struct sockaddr *)&relay_bind, sizeof(relay_bind)) < 0) {
        perror("bind fou_sock");
        return 1;
    }

    struct sockaddr_in fou_dst;
    memset(&fou_dst, 0, sizeof(fou_dst));
    fou_dst.sin_family = AF_INET;
    fou_dst.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    fou_dst.sin_port = htons((uint16_t)fou_port);

    int wire_sock;
    struct sockaddr_in wire_bind, remote_addr;
    memset(&wire_bind, 0, sizeof(wire_bind));
    wire_bind.sin_family = AF_INET;
    inet_pton(AF_INET, local_pub, &wire_bind.sin_addr);

    memset(&remote_addr, 0, sizeof(remote_addr));
    remote_addr.sin_family = AF_INET;
    inet_pton(AF_INET, remote_pub, &remote_addr.sin_addr);

    if (mode == 1 || mode == 2) {
        wire_sock = socket(AF_INET, SOCK_RAW, IPPROTO_ICMP);
        if (wire_sock < 0) { perror("raw icmp sock"); return 1; }
        if (bind(wire_sock, (struct sockaddr *)&wire_bind, sizeof(wire_bind)) < 0) {
            perror("bind raw icmp");
            return 1;
        }
    } else {
        wire_sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (wire_sock < 0) { perror("dns udp sock"); return 1; }
        int one = 1;
        setsockopt(wire_sock, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
#ifdef SO_REUSEPORT
        setsockopt(wire_sock, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one));
#endif
        wire_bind.sin_port = htons(53);
        remote_addr.sin_port = htons(53);
        if (bind(wire_sock, (struct sockaddr *)&wire_bind, sizeof(wire_bind)) < 0) {
            perror("bind dns port 53");
            return 1;
        }
    }

    uint32_t tx_seq = 0;
    uint16_t icmp_seq = 1;
    uint8_t tx_parity[MAX_PAYLOAD + 4];
    uint16_t tx_parity_len = 0;

    uint8_t buf[2048];
    int maxfd = (fou_sock > wire_sock ? fou_sock : wire_sock) + 1;

    while (running) {
        fd_set rfds;
        FD_ZERO(&rfds);
        FD_SET(fou_sock, &rfds);
        FD_SET(wire_sock, &rfds);

        int ret = select(maxfd, &rfds, NULL, NULL, NULL);
        if (ret < 0) {
            if (errno == EINTR) continue;
            break;
        }

        /* 1. Outgoing packet from local FOU tunnel -> Disguise + FEC + Encrypt -> Remote */
        if (FD_ISSET(fou_sock, &rfds)) {
            ssize_t n = recv(fou_sock, buf, sizeof(buf), 0);
            if (n > 0 && n <= MAX_PAYLOAD) {
                uint16_t plen = (uint16_t)n;
                uint8_t flags = (fec_on ? 0x01 : 0x00) | (enc_on ? 0x02 : 0x00);

                if (!fec_on) {
                    send_wire_packet(wire_sock, mode, tun_id, &icmp_seq, &remote_addr,
                                     PKT_DATA, flags, 0, tx_seq++, buf, plen, enc_on, key);
                } else {
                    uint32_t group_id = tx_seq / FEC_K;
                    uint8_t slot = (uint8_t)(tx_seq % FEC_K);

                    send_wire_packet(wire_sock, mode, tun_id, &icmp_seq, &remote_addr,
                                     PKT_DATA, flags, slot, tx_seq, buf, plen, enc_on, key);

                    if (slot == 0) {
                        memset(tx_parity, 0, sizeof(tx_parity));
                        tx_parity_len = 0;
                    }
                    uint8_t framed[MAX_PAYLOAD + 4];
                    framed[0] = (plen >> 8) & 0xff;
                    framed[1] = plen & 0xff;
                    memcpy(framed + 2, buf, plen);
                    size_t flen = (size_t)plen + 2;
                    for (size_t b = 0; b < flen; ++b) tx_parity[b] ^= framed[b];
                    if (flen > tx_parity_len) tx_parity_len = (uint16_t)flen;

                    tx_seq++;
                    if (slot == FEC_K - 1) {
                        send_wire_packet(wire_sock, mode, tun_id, &icmp_seq, &remote_addr,
                                         PKT_PARITY, flags, FEC_K, group_id,
                                         tx_parity, tx_parity_len, enc_on, key);
                    }
                }
            }
        }

        /* 2. Incoming disguised packet from Remote -> Verify + Decrypt + FEC -> Local FOU */
        if (FD_ISSET(wire_sock, &rfds)) {
            struct sockaddr_in src;
            socklen_t slen = sizeof(src);
            ssize_t n = recvfrom(wire_sock, buf, sizeof(buf), 0, (struct sockaddr *)&src, &slen);
            if (n <= 0) continue;
            if (src.sin_addr.s_addr != remote_addr.sin_addr.s_addr) continue;

            size_t offset = 0;
            if (mode == 1 || mode == 2) {
                if (n < (ssize_t)sizeof(struct iphdr)) continue;
                size_t ip_hlen = (size_t)(((struct iphdr *)buf)->ihl) * 4;
                if (ip_hlen < 20 || (size_t)n < ip_hlen + 8 + WIRE_HDR_SZ) continue;
                offset = ip_hlen + 8;
            } else {
                if ((size_t)n < 29 + WIRE_HDR_SZ) continue;
                offset = 29;
            }

            uint8_t *wire = buf + offset;
            size_t wlen = (size_t)n - offset;

            if (wire[0] != 'N' || wire[1] != 'E' || wire[2] != 'C' || wire[3] != 'O') continue;
            if (wire[4] != tun_id) continue;

            uint8_t pkt_type = wire[5];
            uint8_t flags = wire[6];
            uint8_t slot = wire[7];
            uint32_t seq = ((uint32_t)wire[8] << 24) | ((uint32_t)wire[9] << 16) |
                           ((uint32_t)wire[10] << 8) | wire[11];
            uint16_t orig_len = ((uint16_t)wire[12] << 8) | wire[13];
            uint32_t rx_tag = ((uint32_t)wire[16] << 24) | ((uint32_t)wire[17] << 16) |
                              ((uint32_t)wire[18] << 8) | wire[19];

            if (WIRE_HDR_SZ + (size_t)orig_len > wlen) continue;
            if (compute_tag32(key, wire, wire + WIRE_HDR_SZ, orig_len) != rx_tag) continue;

            uint8_t *payload = wire + WIRE_HDR_SZ;
            if ((flags & 0x02) && orig_len > 0) {
                if (!enc_on) continue;
                crypt_payload(key, wire, payload, orig_len);
            } else if (!(flags & 0x02) && enc_on) {
                continue;
            }

            if (pkt_type == PKT_DATA) {
                if (orig_len > 0 && orig_len <= MAX_PAYLOAD) {
                    sendto(fou_sock, payload, orig_len, 0, (struct sockaddr *)&fou_dst, sizeof(fou_dst));
                }
                if ((flags & 0x01) && slot < FEC_K && orig_len <= MAX_PAYLOAD) {
                    uint32_t group_id = seq / FEC_K;
                    fec_group_t *g = &rx_groups[group_id % RX_GROUPS];
                    if (!g->active || g->group_id != group_id) {
                        memset(g, 0, sizeof(*g));
                        g->active = 1;
                        g->group_id = group_id;
                    }
                    if (!g->have_slot[slot]) {
                        g->have_slot[slot] = 1;
                        g->slot_len[slot] = orig_len;
                        g->slot_data[slot][0] = (orig_len >> 8) & 0xff;
                        g->slot_data[slot][1] = orig_len & 0xff;
                        memcpy(g->slot_data[slot] + 2, payload, orig_len);
                        g->received_count++;
                        try_recover_group(g, fou_sock, &fou_dst);
                    }
                }
            } else if (pkt_type == PKT_PARITY) {
                uint32_t group_id = seq;
                fec_group_t *g = &rx_groups[group_id % RX_GROUPS];
                if (!g->active || g->group_id != group_id) {
                    memset(g, 0, sizeof(*g));
                    g->active = 1;
                    g->group_id = group_id;
                }
                if (!g->have_parity && orig_len >= 2 && orig_len <= MAX_PAYLOAD + 2) {
                    g->have_parity = 1;
                    g->parity_len = orig_len;
                    memcpy(g->parity_data, payload, orig_len);
                    try_recover_group(g, fou_sock, &fou_dst);
                }
            }
        }
    }

    close(fou_sock);
    close(wire_sock);
    return 0;
}
EOF

    mkdir -p /usr/local/sbin
    if gcc -O2 -Wall "$TMP_C" -o "$RELAY_BIN"; then
        chmod +x "$RELAY_BIN"
        rm -f "$TMP_C"
        echo -e "${GREEN}[+] neco-relay built successfully.${RESET}"
        return 0
    else
        rm -f "$TMP_C"
        echo -e "${RED}[!] Failed to compile neco-relay.${RESET}"
        return 1
    fi
}

stop_tunnel_runtime() {
    local id=$1
    local TUN_NAME="neco-${id}"
    local octet=$(get_subnet_octet "$id")
    local FOREIGN_TUN_IP="132.168.${octet}.1"
    local TABLE_ID=$((1000 + id))
    local FOU_PORT=$((15500 + id))
    local PID_FILE="/run/neco-relay-${id}.pid"

    if [[ -f "$PID_FILE" ]]; then
        local rpid
        rpid=$(cat "$PID_FILE" 2>/dev/null)
        [[ -n "$rpid" ]] && kill "$rpid" 2>/dev/null
        rm -f "$PID_FILE"
    fi
    pkill -f "^${RELAY_BIN} ${id} " 2>/dev/null

    sudo ip tunnel del "$TUN_NAME" 2>/dev/null
    sudo ip fou del port "$FOU_PORT" 2>/dev/null
    sudo ip rule del from "$FOREIGN_TUN_IP" table "$TABLE_ID" 2>/dev/null
    sudo ip route flush table "$TABLE_ID" 2>/dev/null
}

rebuild_nat() {
    # Remove only previous neco tunnel PREROUTING rules (132.168.x.x)
    iptables -t nat -S PREROUTING 2>/dev/null | grep "132\.168\." | sed 's/^-A /-D /' | while read -r rule; do
        iptables -t nat $rule 2>/dev/null
    done

    # Remove only previous neco POSTROUTING MASQUERADE rules
    iptables -t nat -S POSTROUTING 2>/dev/null | grep -E "^-A POSTROUTING (-o neco-[0-9]+ )?-j MASQUERADE$" | sed 's/^-A /-D /' | while read -r rule; do
        iptables -t nat $rule 2>/dev/null
    done

    local has_iran=0
    local has_masq=0
    local has_realip=0

    while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass; do
        [[ -z "$id" ]] && continue
        fwd_mode=${fwd_mode:-masquerade}

        if [[ "$loc" == "1" ]]; then
            has_iran=1
            local octet=$(get_subnet_octet "$id")
            local IRAN_TUN_IP="132.168.${octet}.2"
            local FOREIGN_TUN_IP="132.168.${octet}.1"
            ssh_port=${ssh_port:-22}

            if [[ "$fwd_mode" == "realip" ]]; then
                has_realip=1
            else
                has_masq=1
            fi

            if [[ "$ports" == "all" || -z "$ports" ]]; then
                iptables -t nat -A PREROUTING -p tcp --dport "$ssh_port" -j DNAT --to-destination "$IRAN_TUN_IP"
                iptables -t nat -A PREROUTING -j DNAT --to-destination "$FOREIGN_TUN_IP"
            else
                IFS=',' read -ra PORT_ARR <<< "${ports// /}"
                for p in "${PORT_ARR[@]}"; do
                    [[ -z "$p" ]] && continue
                    iptables -t nat -A PREROUTING -p tcp --dport "$p" -j DNAT --to-destination "$FOREIGN_TUN_IP"
                    iptables -t nat -A PREROUTING -p udp --dport "$p" -j DNAT --to-destination "$FOREIGN_TUN_IP"
                done
            fi
        fi
    done < "$CONFIG_FILE"

    if [[ "$has_iran" == "1" ]]; then
        sysctl net.ipv4.ip_forward=1 >/dev/null
        if [[ "$has_masq" == "1" && "$has_realip" == "0" ]]; then
            iptables -t nat -A POSTROUTING -j MASQUERADE
        elif [[ "$has_masq" == "1" && "$has_realip" == "1" ]]; then
            while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass; do
                [[ -z "$id" ]] && continue
                fwd_mode=${fwd_mode:-masquerade}
                if [[ "$loc" == "1" && "$fwd_mode" == "masquerade" ]]; then
                    iptables -t nat -A POSTROUTING -o "neco-${id}" -j MASQUERADE
                fi
            done < "$CONFIG_FILE"
        fi
    fi
}

apply_single_tunnel() {
    local id=$1
    local loc=$2
    local IP_IRAN=$3
    local IP_FOREIGN=$4
    local fwd_mode=${5:-masquerade}
    local disguise=${6:-none}
    local fec=${7:-off}
    local enc_pass=${8:-off}

    local TUN_NAME="neco-${id}"
    local octet=$(get_subnet_octet "$id")
    local IRAN_TUN_IP="132.168.${octet}.2"
    local FOREIGN_TUN_IP="132.168.${octet}.1"
    local TABLE_ID=$((1000 + id))
    local FOU_PORT=$((15500 + id))
    local RELAY_PORT=$((16500 + id))

    stop_tunnel_runtime "$id"

    if [[ "$disguise" == "none" ]]; then
        # Pure Kernel GRE (exact original method)
        if [[ "$loc" == "1" ]]; then
            echo "[*] Running config for IRAN server ($TUN_NAME | mode: $fwd_mode | disguise: none)..."
            # sudo iptables -t mangle -A POSTROUTING -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1380
            # sudo ip link set dev eth0 mtu 1476
            sudo ip tunnel add "$TUN_NAME" mode gre local "$IP_IRAN" remote "$IP_FOREIGN" ttl 255
            sudo ip link set "$TUN_NAME" up
            sudo ip addr add "${IRAN_TUN_IP}/30" dev "$TUN_NAME"
            sysctl net.ipv4.ip_forward=1
        elif [[ "$loc" == "2" ]]; then
            echo "[*] Running config for FOREIGN server ($TUN_NAME | mode: $fwd_mode | disguise: none)..."
            sudo ip tunnel add "$TUN_NAME" mode gre local "$IP_FOREIGN" remote "$IP_IRAN" ttl 255
            sudo ip link set "$TUN_NAME" up
            sudo ip addr add "${FOREIGN_TUN_IP}/30" dev "$TUN_NAME"
            sudo iptables -C INPUT --proto icmp -j DROP 2>/dev/null || sudo iptables -A INPUT --proto icmp -j DROP
        fi
    else
        # Disguised FOU + neco-relay (ICMP Request / ICMP Reply / DNS + toggleable FEC + Encryption)
        ensure_relay_binary || return 1
        modprobe fou 2>/dev/null
        modprobe ip_gre 2>/dev/null

        local LOCAL_PUB="$IP_IRAN"
        local REMOTE_PUB="$IP_FOREIGN"
        local LOCAL_TUN_IP="$IRAN_TUN_IP"
        if [[ "$loc" == "2" ]]; then
            LOCAL_PUB="$IP_FOREIGN"
            REMOTE_PUB="$IP_IRAN"
            LOCAL_TUN_IP="$FOREIGN_TUN_IP"
        fi

        echo "[*] Running disguised tunnel ($TUN_NAME | disguise: $disguise | FEC: $fec | mode: $fwd_mode)..."
        sudo ip fou add port "$FOU_PORT" ipproto 47 local 127.0.0.1
        sudo ip tunnel add "$TUN_NAME" mode gre local 127.0.0.1 remote 127.0.0.1 ttl 255 \
            encap fou encap-sport "$FOU_PORT" encap-dport "$RELAY_PORT"
        sudo ip link set "$TUN_NAME" mtu 1360 up
        sudo ip addr add "${LOCAL_TUN_IP}/30" dev "$TUN_NAME"

        if [[ "$disguise" == "icmp-request" ]]; then
            # Prevent kernel from sending duplicate ping replies while relay receives raw ICMP
            sudo sysctl -w net.ipv4.icmp_echo_ignore_all=1 >/dev/null
        fi

        local fec_flag=0
        [[ "$fec" == "on" ]] && fec_flag=1

        local enc_flag=0
        local pass_arg="none"
        if [[ "$enc_pass" != "off" && -n "$enc_pass" ]]; then
            enc_flag=1
            pass_arg="$enc_pass"
        fi

        nohup "$RELAY_BIN" "$id" "$disguise" "$LOCAL_PUB" "$REMOTE_PUB" "$FOU_PORT" "$RELAY_PORT" "$fec_flag" "$enc_flag" "$pass_arg" >/var/log/neco-relay-${id}.log 2>&1 &
        echo $! > "/run/neco-relay-${id}.pid"
        sleep 0.3

        if [[ "$loc" == "1" ]]; then
            sysctl net.ipv4.ip_forward=1 >/dev/null
        fi
    fi

    # Real IP Policy Routing on FOREIGN server (works for both Plain GRE and Disguised modes)
    if [[ "$loc" == "2" && "$fwd_mode" == "realip" ]]; then
        sudo sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null
        sudo sysctl -w "net.ipv4.conf.${TUN_NAME}.rp_filter=0" >/dev/null
        sudo ip route replace default via "$IRAN_TUN_IP" dev "$TUN_NAME" table "$TABLE_ID"
        sudo ip rule add from "$FOREIGN_TUN_IP" table "$TABLE_ID"
    fi
}

apply_all_tunnels() {
    while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass; do
        [[ -z "$id" ]] && continue
        fwd_mode=${fwd_mode:-masquerade}
        disguise=${disguise:-none}
        fec=${fec:-off}
        enc_pass=${enc_pass:-off}
        apply_single_tunnel "$id" "$loc" "$ip_ir" "$ip_fo" "$fwd_mode" "$disguise" "$fec" "$enc_pass"
    done < "$CONFIG_FILE"
    rebuild_nat
    echo -e "${GREEN}[+] All tunnels applied successfully.${RESET}"
}

setup_persistence() {
    local CURRENT_SCRIPT
    CURRENT_SCRIPT=$(realpath "$0" 2>/dev/null || echo "$0")

    if [[ -f "$CURRENT_SCRIPT" && "$CURRENT_SCRIPT" != "$BIN_PATH" ]]; then
        cp -f "$CURRENT_SCRIPT" "$BIN_PATH" 2>/dev/null
        chmod +x "$BIN_PATH" 2>/dev/null
    fi

    if [[ -f "$BIN_PATH" ]] && command -v systemctl >/dev/null 2>&1; then
        cat <<EOF > "$SERVICE_FILE"
[Unit]
Description=Neco GRE Tunnel Persistence Service
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$BIN_PATH --restore
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload >/dev/null 2>&1
        systemctl enable neco-gre.service >/dev/null 2>&1
    fi
}

pick_disguise_prompt() {
    echo "Select Disguise (Wire Protocol):"
    echo "1 - None (Plain GRE - Fastest, original method)"
    echo "2 - ICMP Request (Ping request disguise - bypasses GRE 47 blocks)"
    echo "3 - ICMP Reply (Ping reply disguise)"
    echo "4 - DNS (UDP port 53 disguise)"
    read -p "Enter 1-4 [default: 1]: " D_OPT
    case "$D_OPT" in
        2) PICKED_DISGUISE="icmp-request" ;;
        3) PICKED_DISGUISE="icmp-reply" ;;
        4) PICKED_DISGUISE="dns" ;;
        *) PICKED_DISGUISE="none" ;;
    esac
}

add_tunnel() {
    echo -e "${YELLOW}--- Add New Tunnel ---${RESET}"
    if [[ -s "$CONFIG_FILE" ]]; then
        echo -n "Existing Tunnel IDs: "
        awk -F'|' 'NF{printf "%s ", $1}' "$CONFIG_FILE"
        echo ""
    fi

    read -p "Enter Tunnel ID (1-224): " TUN_ID
    if ! [[ "$TUN_ID" =~ ^[1-9][0-9]*$ ]] || (( TUN_ID > 224 )); then
        echo -e "${RED}[!] Invalid Tunnel ID. Please enter a number between 1 and 224.${RESET}"
        return
    fi

    if grep -q "^${TUN_ID}|" "$CONFIG_FILE"; then
        echo -e "${RED}[!] Tunnel ID ${TUN_ID} already exists. Choose a different ID or delete it first.${RESET}"
        return
    fi

    local octet=$(get_subnet_octet "$TUN_ID")
    echo -e "${CYAN}[*] Interface: neco-${TUN_ID} | Subnet: 132.168.${octet}.0/30${RESET}"

    echo "Select server location:"
    echo "1 - IRAN"
    echo "2 - FOREIGN"
    read -p "Enter 1 or 2: " LOCATION

    if [[ "$LOCATION" != "1" && "$LOCATION" != "2" ]]; then
        echo -e "${RED}[!] Invalid selection. Please enter 1 or 2.${RESET}"
        return
    fi

    read -p "Enter IRAN server IP: " IP_IRAN
    read -p "Enter FOREIGN server IP: " IP_FOREIGN

    echo "Select Forward Mode:"
    echo "1 - Masquerade (Default)"
    echo "2 - Real IP"
    read -p "Enter 1 or 2 [default: 1]: " MODE_OPT
    local FWD_MODE="masquerade"
    [[ "$MODE_OPT" == "2" ]] && FWD_MODE="realip"

    pick_disguise_prompt
    local DISGUISE="$PICKED_DISGUISE"
    local FEC="off"
    local ENC_PASS="off"

    if [[ "$DISGUISE" != "none" ]]; then
        read -p "Enable FEC (Forward Error Correction for packet loss)? [y/N]: " FEC_OPT
        [[ "$FEC_OPT" == [yY]* ]] && FEC="on"

        read -p "Enable Payload Encryption? [y/N]: " ENC_OPT
        if [[ "$ENC_OPT" == [yY]* ]]; then
            read -p "Enter Encryption Passphrase (must match on both servers): " INPUT_PASS
            INPUT_PASS=${INPUT_PASS//|/}
            [[ -n "$INPUT_PASS" ]] && ENC_PASS="$INPUT_PASS"
        fi
    fi

    local PORTS="all"
    local SSH_PORT="22"

    if [[ "$LOCATION" == "1" ]]; then
        read -p "Enter ports to forward (e.g. 443,8443 or 1000:2000) [default: all]: " INPUT_PORTS
        PORTS=${INPUT_PORTS:-all}
        PORTS=${PORTS// /}
        if [[ "$PORTS" == "all" ]]; then
            read -p "Enter SSH port to keep on IRAN [default: 22]: " INPUT_SSH
            SSH_PORT=${INPUT_SSH:-22}
        fi
    fi

    echo "${TUN_ID}|${LOCATION}|${IP_IRAN}|${IP_FOREIGN}|${PORTS}|${SSH_PORT}|${FWD_MODE}|${DISGUISE}|${FEC}|${ENC_PASS}" >> "$CONFIG_FILE"
    apply_single_tunnel "$TUN_ID" "$LOCATION" "$IP_IRAN" "$IP_FOREIGN" "$FWD_MODE" "$DISGUISE" "$FEC" "$ENC_PASS"
    rebuild_nat
    setup_persistence
    echo -e "${GREEN}[+] Tunnel neco-${TUN_ID} created and active (Mode: ${FWD_MODE} | Disguise: ${DISGUISE} | FEC: ${FEC}).${RESET}"
}

list_tunnels() {
    echo -e "${CYAN}--- Configured Tunnels ---${RESET}"
    if [[ ! -s "$CONFIG_FILE" ]]; then
        echo "No tunnels configured."
        return 1
    fi
    printf "%-4s %-8s %-7s %-15s %-15s %-16s %-10s %-12s %-5s %-5s %-8s\n" \
        "ID" "IFACE" "ROLE" "IRAN IP" "FOREIGN IP" "SUBNET" "MODE" "DISGUISE" "FEC" "ENC" "PORTS"
    echo "-------------------------------------------------------------------------------------------------------------------"
    while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass; do
        [[ -z "$id" ]] && continue
        fwd_mode=${fwd_mode:-masquerade}
        disguise=${disguise:-none}
        fec=${fec:-off}
        local enc_disp="off"
        [[ -n "$enc_pass" && "$enc_pass" != "off" ]] && enc_disp="on"
        local role="FOREIGN"
        [[ "$loc" == "1" ]] && role="IRAN"
        local octet=$(get_subnet_octet "$id")
        printf "%-4s %-8s %-7s %-15s %-15s %-16s %-10s %-12s %-5s %-5s %-8s\n" \
            "$id" "neco-$id" "$role" "$ip_ir" "$ip_fo" "132.168.${octet}.0/30" "$fwd_mode" "$disguise" "$fec" "$enc_disp" "$ports"
    done < "$CONFIG_FILE"
    echo ""
    return 0
}

edit_ports() {
    list_tunnels || return
    read -p "Enter Tunnel ID to edit ports: " TARGET_ID
    if ! grep -q "^${TARGET_ID}|" "$CONFIG_FILE"; then
        echo -e "${RED}[!] Tunnel ID $TARGET_ID not found.${RESET}"
        return
    fi

    local line=$(grep "^${TARGET_ID}|" "$CONFIG_FILE")
    IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass <<< "$line"

    if [[ "$loc" != "1" ]]; then
        echo -e "${YELLOW}[!] Port forwarding rules are only configured on the IRAN server.${RESET}"
        return
    fi

    echo "Current ports for neco-${id}: ${YELLOW}${ports}${RESET} (SSH port: ${ssh_port})"
    echo "1 - Set / Replace ports (e.g. 443,8443 or 1000:2000 or all)"
    echo "2 - Add port(s) to current list"
    echo "3 - Remove port(s) from current list"
    echo "4 - Change excluded SSH port (when mode is all)"
    read -p "Select option: " P_OPT

    case "$P_OPT" in
        1)
            read -p "Enter new ports (or 'all'): " NEW_PORTS
            NEW_PORTS=${NEW_PORTS// /}
            [[ -z "$NEW_PORTS" ]] && return
            ports="$NEW_PORTS"
            ;;
        2)
            read -p "Enter port(s) to add (comma-separated): " ADD_PORTS
            ADD_PORTS=${ADD_PORTS// /}
            [[ -z "$ADD_PORTS" ]] && return
            if [[ "$ports" == "all" ]]; then
                ports="$ADD_PORTS"
            else
                ports="${ports},${ADD_PORTS}"
            fi
            ;;
        3)
            if [[ "$ports" == "all" ]]; then
                echo -e "${YELLOW}[!] Tunnel is currently set to 'all'. Use option 1 to set specific ports.${RESET}"
                return
            fi
            read -p "Enter port(s) to remove (comma-separated): " REM_PORTS
            REM_PORTS=${REM_PORTS// /}
            IFS=',' read -ra CUR_ARR <<< "$ports"
            IFS=',' read -ra REM_ARR <<< "$REM_PORTS"
            local updated=()
            for cp in "${CUR_ARR[@]}"; do
                local remove=0
                for rp in "${REM_ARR[@]}"; do
                    [[ "$cp" == "$rp" ]] && remove=1
                done
                [[ "$remove" == "0" ]] && updated+=("$cp")
            done
            if [[ ${#updated[@]} -eq 0 ]]; then
                ports="all"
            else
                ports=$(IFS=','; echo "${updated[*]}")
            fi
            ;;
        4)
            read -p "Enter new SSH port [current: $ssh_port]: " NEW_SSH
            [[ -n "$NEW_SSH" ]] && ssh_port="$NEW_SSH"
            ;;
        *)
            echo -e "${RED}[!] Invalid option.${RESET}"
            return
            ;;
    esac

    local TMP_FILE=$(mktemp)
    while IFS='|' read -r c_id c_loc c_ir c_fo c_ports c_ssh c_mode c_dis c_fec c_enc; do
        [[ -z "$c_id" ]] && continue
        c_mode=${c_mode:-masquerade}; c_dis=${c_dis:-none}; c_fec=${c_fec:-off}; c_enc=${c_enc:-off}
        if [[ "$c_id" == "$TARGET_ID" ]]; then
            echo "${c_id}|${c_loc}|${c_ir}|${c_fo}|${ports}|${ssh_port}|${c_mode}|${c_dis}|${c_fec}|${c_enc}" >> "$TMP_FILE"
        else
            echo "${c_id}|${c_loc}|${c_ir}|${c_fo}|${c_ports}|${c_ssh}|${c_mode}|${c_dis}|${c_fec}|${c_enc}" >> "$TMP_FILE"
        fi
    done < "$CONFIG_FILE"
    mv "$TMP_FILE" "$CONFIG_FILE"

    rebuild_nat
    echo -e "${GREEN}[+] Ports updated for neco-${TARGET_ID} -> ${ports}${RESET}"
}

edit_forward_mode() {
    list_tunnels || return
    read -p "Enter Tunnel ID to edit Forward Mode (or 'all' for all tunnels): " TARGET_ID

    if [[ "$TARGET_ID" != "all" ]] && ! grep -q "^${TARGET_ID}|" "$CONFIG_FILE"; then
        echo -e "${RED}[!] Tunnel ID $TARGET_ID not found.${RESET}"
        return
    fi

    echo "Select new Forward Mode:"
    echo "1 - Masquerade (Default)"
    echo "2 - Real IP"
    read -p "Enter 1 or 2: " M_OPT

    local NEW_MODE=""
    [[ "$M_OPT" == "1" ]] && NEW_MODE="masquerade"
    [[ "$M_OPT" == "2" ]] && NEW_MODE="realip"
    if [[ -z "$NEW_MODE" ]]; then
        echo -e "${RED}[!] Invalid selection.${RESET}"
        return
    fi

    local TMP_FILE=$(mktemp)
    while IFS='|' read -r c_id c_loc c_ir c_fo c_ports c_ssh c_mode c_dis c_fec c_enc; do
        [[ -z "$c_id" ]] && continue
        c_dis=${c_dis:-none}; c_fec=${c_fec:-off}; c_enc=${c_enc:-off}
        if [[ "$TARGET_ID" == "all" || "$c_id" == "$TARGET_ID" ]]; then
            echo "${c_id}|${c_loc}|${c_ir}|${c_fo}|${c_ports}|${c_ssh}|${NEW_MODE}|${c_dis}|${c_fec}|${c_enc}" >> "$TMP_FILE"
        else
            echo "${c_id}|${c_loc}|${c_ir}|${c_fo}|${c_ports}|${c_ssh}|${c_mode}|${c_dis}|${c_fec}|${c_enc}" >> "$TMP_FILE"
        fi
    done < "$CONFIG_FILE"
    mv "$TMP_FILE" "$CONFIG_FILE"

    if [[ "$TARGET_ID" == "all" ]]; then
        apply_all_tunnels
    else
        local line=$(grep "^${TARGET_ID}|" "$CONFIG_FILE")
        IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass <<< "$line"
        apply_single_tunnel "$id" "$loc" "$ip_ir" "$ip_fo" "$fwd_mode" "${disguise:-none}" "${fec:-off}" "${enc_pass:-off}"
        rebuild_nat
    fi

    echo -e "${GREEN}[+] Forward mode updated to '${NEW_MODE}'.${RESET}"
}

edit_disguise_fec_enc() {
    list_tunnels || return
    echo -e "${YELLOW}--- Disguise / FEC / Encryption Control ---${RESET}"
    echo "1 - Toggle FEC (ON / OFF)"
    echo "2 - Change Disguise (None / ICMP Request / ICMP Reply / DNS)"
    echo "3 - Toggle Encryption (ON / OFF)"
    echo "4 - View Relay Logs for a Tunnel"
    read -p "Select option (1-4): " DFE_OPT

    if [[ "$DFE_OPT" == "4" ]]; then
        read -p "Enter Tunnel ID to view logs: " LOG_ID
        if [[ -f "/var/log/neco-relay-${LOG_ID}.log" ]]; then
            tail -n 25 "/var/log/neco-relay-${LOG_ID}.log"
        else
            echo "No relay log found for neco-${LOG_ID} (plain GRE mode does not use relay)."
        fi
        return
    fi

    read -p "Enter Tunnel ID (or 'all' for all tunnels): " TARGET_ID
    if [[ "$TARGET_ID" != "all" ]] && ! grep -q "^${TARGET_ID}|" "$CONFIG_FILE"; then
        echo -e "${RED}[!] Tunnel ID $TARGET_ID not found.${RESET}"
        return
    fi

    case "$DFE_OPT" in
        1)
            echo "Set FEC (Forward Error Correction):"
            echo "1 - ON  (Recover packet loss)"
            echo "2 - OFF (Lowest overhead)"
            read -p "Enter 1 or 2: " F_CHOICE
            local NEW_FEC=""
            [[ "$F_CHOICE" == "1" ]] && NEW_FEC="on"
            [[ "$F_CHOICE" == "2" ]] && NEW_FEC="off"
            [[ -z "$NEW_FEC" ]] && { echo -e "${RED}[!] Invalid option.${RESET}"; return; }

            local TMP_FILE=$(mktemp)
            while IFS='|' read -r c_id c_loc c_ir c_fo c_ports c_ssh c_mode c_dis c_fec c_enc; do
                [[ -z "$c_id" ]] && continue
                c_mode=${c_mode:-masquerade}; c_dis=${c_dis:-none}; c_enc=${c_enc:-off}
                if [[ "$TARGET_ID" == "all" || "$c_id" == "$TARGET_ID" ]]; then
                    if [[ "$c_dis" == "none" && "$NEW_FEC" == "on" ]]; then
                        echo -e "${YELLOW}[!] Tunnel neco-${c_id} uses 'none' (plain GRE). Switching its disguise to 'icmp-request' so FEC can run.${RESET}"
                        c_dis="icmp-request"
                    fi
                    echo "${c_id}|${c_loc}|${c_ir}|${c_fo}|${c_ports}|${c_ssh}|${c_mode}|${c_dis}|${NEW_FEC}|${c_enc}" >> "$TMP_FILE"
                else
                    echo "${c_id}|${c_loc}|${c_ir}|${c_fo}|${c_ports}|${c_ssh}|${c_mode}|${c_dis}|${c_fec}|${c_enc}" >> "$TMP_FILE"
                fi
            done < "$CONFIG_FILE"
            mv "$TMP_FILE" "$CONFIG_FILE"
            ;;
        2)
            pick_disguise_prompt
            local NEW_DIS="$PICKED_DISGUISE"
            local TMP_FILE=$(mktemp)
            while IFS='|' read -r c_id c_loc c_ir c_fo c_ports c_ssh c_mode c_dis c_fec c_enc; do
                [[ -z "$c_id" ]] && continue
                c_mode=${c_mode:-masquerade}; c_fec=${c_fec:-off}; c_enc=${c_enc:-off}
                if [[ "$TARGET_ID" == "all" || "$c_id" == "$TARGET_ID" ]]; then
                    local adj_fec="$c_fec"
                    local adj_enc="$c_enc"
                    if [[ "$NEW_DIS" == "none" ]]; then
                        adj_fec="off"
                        adj_enc="off"
                    fi
                    echo "${c_id}|${c_loc}|${c_ir}|${c_fo}|${c_ports}|${c_ssh}|${c_mode}|${NEW_DIS}|${adj_fec}|${adj_enc}" >> "$TMP_FILE"
                else
                    echo "${c_id}|${c_loc}|${c_ir}|${c_fo}|${c_ports}|${c_ssh}|${c_mode}|${c_dis}|${c_fec}|${c_enc}" >> "$TMP_FILE"
                fi
            done < "$CONFIG_FILE"
            mv "$TMP_FILE" "$CONFIG_FILE"
            ;;
        3)
            echo "Set Payload Encryption:"
            echo "1 - ON  (Encrypt traffic with passphrase)"
            echo "2 - OFF"
            read -p "Enter 1 or 2: " E_CHOICE
            local NEW_ENC="off"
            if [[ "$E_CHOICE" == "1" ]]; then
                read -p "Enter Encryption Passphrase (same on both servers): " E_PASS
                E_PASS=${E_PASS//|/}
                [[ -z "$E_PASS" ]] && { echo -e "${RED}[!] Passphrase cannot be empty.${RESET}"; return; }
                NEW_ENC="$E_PASS"
            elif [[ "$E_CHOICE" != "2" ]]; then
                echo -e "${RED}[!] Invalid option.${RESET}"
                return
            fi

            local TMP_FILE=$(mktemp)
            while IFS='|' read -r c_id c_loc c_ir c_fo c_ports c_ssh c_mode c_dis c_fec c_enc; do
                [[ -z "$c_id" ]] && continue
                c_mode=${c_mode:-masquerade}; c_dis=${c_dis:-none}; c_fec=${c_fec:-off}
                if [[ "$TARGET_ID" == "all" || "$c_id" == "$TARGET_ID" ]]; then
                    if [[ "$c_dis" == "none" && "$NEW_ENC" != "off" ]]; then
                        echo -e "${YELLOW}[!] Tunnel neco-${c_id} uses 'none' (plain GRE). Switching its disguise to 'icmp-request' for encryption.${RESET}"
                        c_dis="icmp-request"
                    fi
                    echo "${c_id}|${c_loc}|${c_ir}|${c_fo}|${c_ports}|${c_ssh}|${c_mode}|${c_dis}|${c_fec}|${NEW_ENC}" >> "$TMP_FILE"
                else
                    echo "${c_id}|${c_loc}|${c_ir}|${c_fo}|${c_ports}|${c_ssh}|${c_mode}|${c_dis}|${c_fec}|${c_enc}" >> "$TMP_FILE"
                fi
            done < "$CONFIG_FILE"
            mv "$TMP_FILE" "$CONFIG_FILE"
            ;;
        *)
            echo -e "${RED}[!] Invalid option.${RESET}"
            return
            ;;
    esac

    if [[ "$TARGET_ID" == "all" ]]; then
        apply_all_tunnels
    else
        local updated_line=$(grep "^${TARGET_ID}|" "$CONFIG_FILE")
        IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass <<< "$updated_line"
        apply_single_tunnel "$id" "$loc" "$ip_ir" "$ip_fo" "$fwd_mode" "${disguise:-none}" "${fec:-off}" "${enc_pass:-off}"
        rebuild_nat
    fi
    echo -e "${GREEN}[+] Settings updated and applied.${RESET}"
}

bulk_update() {
    list_tunnels || return
    echo -e "${YELLOW}--- Bulk Update (Change IP) ---${RESET}"
    echo "1 - Change IRAN IP"
    echo "2 - Change FOREIGN IP"
    read -p "Select option (1 or 2): " B_OPT

    if [[ "$B_OPT" != "1" && "$B_OPT" != "2" ]]; then
        echo -e "${RED}[!] Invalid option.${RESET}"
        return
    fi

    read -p "Enter Tunnel ID to update (or 'all' for all tunnels): " TARGET_ID
    if [[ "$TARGET_ID" != "all" ]] && ! grep -q "^${TARGET_ID}|" "$CONFIG_FILE"; then
        echo -e "${RED}[!] Tunnel ID $TARGET_ID not found.${RESET}"
        return
    fi

    local CURRENT_HINT=""
    if [[ "$TARGET_ID" != "all" ]]; then
        local cur_line=$(grep "^${TARGET_ID}|" "$CONFIG_FILE")
        IFS='|' read -r _ _ cur_ir cur_fo _ _ _ _ _ _ <<< "$cur_line"
        if [[ "$B_OPT" == "1" ]]; then
            CURRENT_HINT=" [current: ${cur_ir}]"
        else
            CURRENT_HINT=" [current: ${cur_fo}]"
        fi
    fi

    local NEW_IP=""
    if [[ "$B_OPT" == "1" ]]; then
        read -p "Enter NEW IRAN IP${CURRENT_HINT}: " NEW_IP
    else
        read -p "Enter NEW FOREIGN IP${CURRENT_HINT}: " NEW_IP
    fi

    NEW_IP=${NEW_IP// /}
    if [[ -z "$NEW_IP" ]]; then
        echo -e "${RED}[!] IP cannot be empty.${RESET}"
        return
    fi

    local TMP_FILE=$(mktemp)
    while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass; do
        [[ -z "$id" ]] && continue
        fwd_mode=${fwd_mode:-masquerade}; disguise=${disguise:-none}; fec=${fec:-off}; enc_pass=${enc_pass:-off}
        if [[ "$TARGET_ID" == "all" || "$id" == "$TARGET_ID" ]]; then
            if [[ "$B_OPT" == "1" ]]; then
                echo "${id}|${loc}|${NEW_IP}|${ip_fo}|${ports}|${ssh_port}|${fwd_mode}|${disguise}|${fec}|${enc_pass}" >> "$TMP_FILE"
            else
                echo "${id}|${loc}|${ip_ir}|${NEW_IP}|${ports}|${ssh_port}|${fwd_mode}|${disguise}|${fec}|${enc_pass}" >> "$TMP_FILE"
            fi
        else
            echo "${id}|${loc}|${ip_ir}|${ip_fo}|${ports}|${ssh_port}|${fwd_mode}|${disguise}|${fec}|${enc_pass}" >> "$TMP_FILE"
        fi
    done < "$CONFIG_FILE"
    mv "$TMP_FILE" "$CONFIG_FILE"

    if [[ "$TARGET_ID" == "all" ]]; then
        apply_all_tunnels
    else
        local updated_line=$(grep "^${TARGET_ID}|" "$CONFIG_FILE")
        IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass <<< "$updated_line"
        apply_single_tunnel "$id" "$loc" "$ip_ir" "$ip_fo" "$fwd_mode" "${disguise:-none}" "${fec:-off}" "${enc_pass:-off}"
        rebuild_nat
    fi

    if [[ "$B_OPT" == "1" ]]; then
        echo -e "${GREEN}[+] IRAN IP updated to ${NEW_IP} for target: ${TARGET_ID}.${RESET}"
    else
        echo -e "${GREEN}[+] FOREIGN IP updated to ${NEW_IP} for target: ${TARGET_ID}.${RESET}"
    fi
}

delete_tunnel() {
    list_tunnels || return
    read -p "Enter Tunnel ID to delete (or 'all' to delete all): " DEL_ID
    if [[ "$DEL_ID" == "all" ]]; then
        while IFS='|' read -r id loc ip_ir ip_fo ports ssh_port fwd_mode disguise fec enc_pass; do
            [[ -z "$id" ]] && continue
            stop_tunnel_runtime "$id"
        done < "$CONFIG_FILE"
        > "$CONFIG_FILE"
        rebuild_nat
        echo -e "${GREEN}[+] All neco tunnels removed.${RESET}"
    else
        if ! grep -q "^${DEL_ID}|" "$CONFIG_FILE"; then
            echo -e "${RED}[!] Tunnel ID $DEL_ID not found.${RESET}"
            return
        fi
        stop_tunnel_runtime "$DEL_ID"
        grep -v "^${DEL_ID}|" "$CONFIG_FILE" > "${CONFIG_FILE}.tmp"
        mv "${CONFIG_FILE}.tmp" "$CONFIG_FILE"
        rebuild_nat
        echo -e "${GREEN}[+] Tunnel neco-${DEL_ID} deleted.${RESET}"
    fi
}

# Handle boot restore execution
if [[ "$1" == "--restore" ]]; then
    apply_all_tunnels
    exit 0
fi

# Ensure systemd service is installed and enabled automatically
setup_persistence

while true; do
    show_banner
    echo "1 - Add New Tunnel (IRAN / FOREIGN)"
    echo "2 - Edit Tunnel Ports"
    echo "3 - Edit Forward Mode (Masquerade / Real IP)"
    echo "4 - Disguise / FEC (ON-OFF) / Encryption"
    echo "5 - Bulk Update (Change IRAN / FOREIGN IP)"
    echo "6 - List Tunnels"
    echo "7 - Delete Tunnel"
    echo "0 - Exit"
    read -p "Select an option: " CHOICE

    case "$CHOICE" in
        1) add_tunnel ;;
        2) edit_ports ;;
        3) edit_forward_mode ;;
        4) edit_disguise_fec_enc ;;
        5) bulk_update ;;
        6) list_tunnels ;;
        7) delete_tunnel ;;
        0) exit 0 ;;
        *) echo -e "${RED}[!] Invalid selection.${RESET}" ;;
    esac
    echo ""
done

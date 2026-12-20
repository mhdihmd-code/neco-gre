#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/if.h>
#include <linux/if_tun.h>
#include <netinet/in.h>
#include <netinet/ip.h>
#include <netinet/ip_icmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define MAGIC_0     'N'
#define MAGIC_1     'I'
#define FL_DATA     0x01
#define FL_PING     0x02

static volatile sig_atomic_t g_running = 1;

static void on_signal(int sig) { (void)sig; g_running = 0; }

static uint32_t hash32(const char *s) {
    uint32_t h = 2166136261u;
    while (*s) { h ^= (uint8_t)(*s++); h *= 16777619u; }
    return h;
}

static uint16_t icmp_cksum(const void *buf, size_t len) {
    const uint16_t *w = (const uint16_t *)buf;
    uint32_t sum = 0;
    while (len > 1) { sum += *w++; len -= 2; }
    if (len == 1) sum += *(const uint8_t *)w;
    while (sum >> 16) sum = (sum & 0xffff) + (sum >> 16);
    return (uint16_t)(~sum);
}

static void xor_mask(uint8_t *data, size_t len, uint32_t key, uint16_t seq) {
    uint32_t k = key ^ ((uint32_t)seq * 2654435761u);
    for (size_t i = 0; i < len; i++) {
        k = k * 1664525u + 1013904223u;
        data[i] ^= (uint8_t)(k >> 24);
    }
}

static int open_tun(const char *name) {
    int fd = open("/dev/net/tun", O_RDWR | O_CLOEXEC);
    if (fd < 0) return -1;
    struct ifreq ifr;
    memset(&ifr, 0, sizeof(ifr));
    ifr.ifr_flags = IFF_TUN | IFF_NO_PI;
    snprintf(ifr.ifr_name, IFNAMSIZ, "%s", name);
    if (ioctl(fd, TUNSETIFF, &ifr) < 0) { close(fd); return -1; }
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    return fd;
}

static void send_icmp_pkt(int rfd, const struct sockaddr_in *dst, uint8_t type,
                          uint16_t id, uint16_t seq, uint8_t flag, uint32_t key,
                          const uint8_t *payload, size_t plen) {
    uint8_t pkt[2048];
    if (plen > sizeof(pkt) - sizeof(struct icmphdr) - 4) return;
    struct icmphdr *ic = (struct icmphdr *)pkt;
    memset(ic, 0, sizeof(*ic));
    ic->type = type;
    ic->code = 0;
    ic->un.echo.id = htons(id);
    ic->un.echo.sequence = htons(seq);

    uint8_t *body = pkt + sizeof(*ic);
    body[0] = MAGIC_0; body[1] = MAGIC_1; body[2] = flag; body[3] = 0;
    if (plen > 0 && payload) {
        memcpy(body + 4, payload, plen);
        xor_mask(body + 4, plen, key, seq);
    }
    size_t total = sizeof(*ic) + 4 + plen;
    ic->checksum = icmp_cksum(pkt, total);
    ssize_t ig = sendto(rfd, pkt, total, MSG_NOSIGNAL, (const struct sockaddr *)dst, sizeof(*dst));
    (void)ig;
}

int main(int argc, char **argv) {
    if (argc < 6) {
        fprintf(stderr, "Usage: neco-icmp <iran|foreign> <tun_name> <remote_pub_ip> <token> <tunnel_id>\n");
        return 1;
    }

    int is_iran = (strcmp(argv[1], "iran") == 0);
    const char *tun_name = argv[2];
    const char *remote_ip = argv[3];
    uint32_t key = hash32(argv[4]);
    int tid = atoi(argv[5]);

    uint16_t echo_id = (uint16_t)(((key ^ (uint32_t)tid) & 0xffff) | 0x0100);
    uint8_t tx_type = is_iran ? ICMP_ECHO : ICMP_ECHOREPLY;
    uint8_t rx_type = is_iran ? ICMP_ECHOREPLY : ICMP_ECHO;

    struct sockaddr_in dst;
    memset(&dst, 0, sizeof(dst));
    dst.sin_family = AF_INET;
    if (inet_pton(AF_INET, remote_ip, &dst.sin_addr) != 1) return 1;

    int tfd = open_tun(tun_name);
    if (tfd < 0) { perror("open_tun"); return 1; }

    int rfd = socket(AF_INET, SOCK_RAW | SOCK_NONBLOCK | SOCK_CLOEXEC, IPPROTO_ICMP);
    if (rfd < 0) { perror("raw_icmp"); close(tfd); return 1; }

    int bsz = 8 * 1024 * 1024;
    setsockopt(rfd, SOL_SOCKET, SO_RCVBUF, &bsz, sizeof(bsz));
    setsockopt(rfd, SOL_SOCKET, SO_SNDBUF, &bsz, sizeof(bsz));
    int mark = 0x1c00 + tid;
    setsockopt(rfd, SOL_SOCKET, SO_MARK, &mark, sizeof(mark));

    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, on_signal);
    signal(SIGINT, on_signal);

    int ep = epoll_create1(EPOLL_CLOEXEC);
    if (ep < 0) { perror("epoll_create1"); close(rfd); close(tfd); return 1; }
    struct epoll_event ev1 = { .events = EPOLLIN, .data.fd = tfd };
    struct epoll_event ev2 = { .events = EPOLLIN, .data.fd = rfd };
    if (epoll_ctl(ep, EPOLL_CTL_ADD, tfd, &ev1) < 0 ||
        epoll_ctl(ep, EPOLL_CTL_ADD, rfd, &ev2) < 0) {
        perror("epoll_ctl");
        close(ep); close(rfd); close(tfd);
        return 1;
    }

    printf("[OK] neco-icmp %s active on %s <-> %s (id=0x%04x, mark=0x%x)\n",
           is_iran ? "IRAN" : "FOREIGN", tun_name, remote_ip, echo_id, mark);
    fflush(stdout);

    uint16_t tx_seq = 1, last_rx_seq = 1;
    time_t last_tx = 0;
    uint8_t buf[2048];
    struct epoll_event events[32];

    while (g_running) {
        int nfds = epoll_wait(ep, events, 32, 1000);
        if (nfds < 0 && errno == EINTR) continue;
        time_t now = time(NULL);

        if (is_iran && (now - last_tx) >= 3) {
            send_icmp_pkt(rfd, &dst, tx_type, echo_id, tx_seq++, FL_PING, key, NULL, 0);
            last_tx = now;
        }
        if (nfds <= 0) continue;

        for (int i = 0; i < nfds; i++) {
            int fd = events[i].data.fd;
            if (fd == tfd) {
                while (1) {
                    ssize_t n = read(tfd, buf, sizeof(buf));
                    if (n <= 0) {
                        if (n < 0 && errno == EINTR) continue;
                        break;
                    }
                    uint16_t seq = is_iran ? tx_seq++ : last_rx_seq;
                    send_icmp_pkt(rfd, &dst, tx_type, echo_id, seq, FL_DATA, key, buf, (size_t)n);
                    last_tx = now;
                }
            } else if (fd == rfd) {
                while (1) {
                    struct sockaddr_in src;
                    socklen_t slen = sizeof(src);
                    ssize_t n = recvfrom(rfd, buf, sizeof(buf), 0, (struct sockaddr *)&src, &slen);
                    if (n <= 0) {
                        if (n < 0 && errno == EINTR) continue;
                        break;
                    }
                    if (src.sin_addr.s_addr != dst.sin_addr.s_addr) continue;
                    if (n < (ssize_t)(sizeof(struct iphdr) + sizeof(struct icmphdr) + 4)) continue;

                    struct iphdr *iph = (struct iphdr *)buf;
                    if (iph->ihl < 5) continue;
                    size_t ihl = (size_t)iph->ihl * 4;
                    if ((size_t)n < ihl + sizeof(struct icmphdr) + 4) continue;

                    struct icmphdr *ic = (struct icmphdr *)(buf + ihl);
                    if (ic->type != rx_type || ntohs(ic->un.echo.id) != echo_id) continue;

                    uint8_t *body = buf + ihl + sizeof(struct icmphdr);
                    size_t blen = (size_t)n - ihl - sizeof(struct icmphdr);
                    if (body[0] != MAGIC_0 || body[1] != MAGIC_1) continue;

                    uint16_t seq = ntohs(ic->un.echo.sequence);
                    if (!is_iran) last_rx_seq = seq;

                    if (body[2] == FL_DATA && blen > 4) {
                        xor_mask(body + 4, blen - 4, key, seq);
                        ssize_t ig = write(tfd, body + 4, blen - 4);
                        (void)ig;
                    }
                }
            }
        }
    }

    close(ep); close(rfd); close(tfd);
    return 0;
}

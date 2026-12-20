#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/netfilter_ipv4.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifndef SO_ORIGINAL_DST
#define SO_ORIGINAL_DST 80
#endif

#ifndef TCP_QUICKACK
#define TCP_QUICKACK 12
#endif

#ifndef TCP_CONGESTION
#define TCP_CONGESTION 13
#endif

#ifndef TCP_USER_TIMEOUT
#define TCP_USER_TIMEOUT 18
#endif

#ifndef TCP_NOTSENT_LOWAT
#define TCP_NOTSENT_LOWAT 25
#endif

#define OBJ_LISTEN_USER 1
#define OBJ_LISTEN_TUN  2
#define OBJ_POOL        3
#define OBJ_SIDE_A      4
#define OBJ_SIDE_B      5

#define PST_CONNECTING  1
#define PST_HS_READ     2
#define PST_READY       3

#define MAX_EVENTS      512
#define CHUNK_SZ        32768
#define MAX_POOL_SLOTS  128
#define MAX_WORKERS     8
#define POOL_TTL_SEC    45
#define HS_TIMEOUT_SEC  6
#define IDLE_TIMEOUT    300
#define HALF_TIMEOUT    15

static const char DECOY_404[] =
    "HTTP/1.1 404 Not Found\r\n"
    "Server: nginx/1.24.0\r\n"
    "Content-Type: text/html\r\n"
    "Content-Length: 153\r\n"
    "Connection: close\r\n\r\n"
    "<html>\r\n<head><title>404 Not Found</title></head>\r\n"
    "<body>\r\n<center><h1>404 Not Found</h1></center>\r\n"
    "<hr><center>nginx/1.24.0</center>\r\n</body>\r\n</html>\r\n";

typedef struct {
    uint64_t state;
    uint8_t buf[8];
    int pos;
} ks_t;

typedef struct {
    int type;
    void *ptr;
} ep_obj_t;

typedef struct {
    uint64_t active_channels;
    uint64_t active_conns;
    uint64_t total_conns;
    uint64_t bytes_a2b;
    uint64_t bytes_b2a;
    uint64_t decoy_hits;
} shared_stats_t;

typedef struct pool_s {
    ep_obj_t obj;
    int fd;
    uint32_t ev;
    int state;
    int slot;
    int counted;
    int dead;
    time_t created;
    time_t last_active;
    ks_t ks_tx;
    ks_t ks_rx;
    uint8_t salt[16];
    uint8_t hs_buf[256];
    size_t hs_len;
    size_t hs_need;
    int hs_stage; /* 0=need salt/hdr, 1=need pad */
    uint8_t cmd_buf[4];
    size_t cmd_got;
    uint8_t out_buf[256];
    size_t out_len;
    size_t out_off;
    struct pool_s *prev;
    struct pool_s *next;
    struct pool_s *next_dead;
} pool_t;

typedef struct pair_s {
    ep_obj_t obj_a;
    ep_obj_t obj_b;
    int a_fd;
    int b_fd;
    uint32_t a_ev;
    uint32_t b_ev;
    int b_connecting;
    int a_eof;
    int b_eof;
    int a_shut_wr;
    int b_shut_wr;
    int dead;
    ks_t ks_tx;
    ks_t ks_rx;
    time_t last_active;
    uint8_t *a_out;
    size_t a_out_len;
    size_t a_out_off;
    size_t a_out_cap;
    uint8_t *b_out;
    size_t b_out_len;
    size_t b_out_off;
    size_t b_out_cap;
    struct pair_s *prev;
    struct pair_s *next;
    struct pair_s *next_dead;
} pair_t;

static volatile sig_atomic_t g_running = 1;
static shared_stats_t *g_stats = NULL;
static int g_is_iran = 0;
static int g_is_stealth = 0;
static uint64_t g_tok64 = 0;
static uint32_t g_tok32 = 0;
static pool_t *g_pool_head = NULL;
static pool_t *g_pool_tail = NULL;
static pool_t *g_dead_pools = NULL;
static pair_t *g_pair_head = NULL;
static pair_t *g_pair_tail = NULL;
static pair_t *g_dead_pairs = NULL;
static pool_t *g_f_slots[MAX_POOL_SLOTS];
static time_t g_f_retry[MAX_POOL_SLOTS];
static int g_iran_pool_count = 0;
static uint8_t g_io_buf[CHUNK_SZ];

static void on_signal(int sig) { (void)sig; g_running = 0; }

static uint64_t hash64(const char *s) {
    uint64_t h = 14695981039346656037ULL;
    while (*s) { h ^= (uint8_t)(*s++); h *= 1099511628211ULL; }
    return h;
}

static uint32_t hash32(const char *s) {
    uint32_t h = 2166136261u;
    while (*s) { h ^= (uint8_t)(*s++); h *= 16777619u; }
    return h;
}

static void fill_random(uint8_t *dst, size_t n) {
    int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
        ssize_t r = read(fd, dst, n);
        close(fd);
        if (r == (ssize_t)n) return;
    }
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    uint64_t x = (uint64_t)ts.tv_nsec ^ ((uint64_t)getpid() << 32) ^ (uint64_t)ts.tv_sec;
    for (size_t i = 0; i < n; i++) {
        x = (x * 6364136223846793005ULL) + 1442695040888963407ULL;
        dst[i] = (uint8_t)(x >> 56);
    }
}

static void ks_init(ks_t *k, uint64_t tok_h, const uint8_t salt[16], uint64_t dir) {
    uint64_t s1 = 0, s2 = 0;
    for (int i = 0; i < 8; i++) s1 = (s1 << 8) | salt[i];
    for (int i = 0; i < 8; i++) s2 = (s2 << 8) | salt[8 + i];
    k->state = tok_h ^ (s1 * 0x9e3779b97f4a7c15ULL) ^
               (s2 * 0xbf58476d1ce4e5b9ULL) ^ (dir * 0x94d049bb133111ebULL);
    k->pos = 8;
}

static void ks_xor(ks_t *k, uint8_t *data, size_t n) {
    for (size_t i = 0; i < n; i++) {
        if (k->pos >= 8) {
            uint64_t z = (k->state += 0x9e3779b97f4a7c15ULL);
            z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL;
            z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL;
            z ^= (z >> 31);
            for (int j = 0; j < 8; j++) k->buf[j] = (uint8_t)((z >> (56 - j * 8)) & 0xff);
            k->pos = 0;
        }
        data[i] ^= k->buf[k->pos++];
    }
}

static void compute_tag(uint64_t tok_h, const uint8_t salt[16], uint8_t tag[4]) {
    ks_t t;
    ks_init(&t, tok_h, salt, 2);
    memset(tag, 0, 4);
    ks_xor(&t, tag, 4);
}

static int resolve_ipv4(const char *host, uint16_t port, struct sockaddr_in *out) {
    memset(out, 0, sizeof(*out));
    out->sin_family = AF_INET;
    out->sin_port = htons(port);
    if (inet_pton(AF_INET, host, &out->sin_addr) == 1) return 0;
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(host, NULL, &hints, &res) != 0 || !res) return -1;
    out->sin_addr = ((struct sockaddr_in *)res->ai_addr)->sin_addr;
    freeaddrinfo(res);
    return 0;
}

static void raise_fd_limit(void) {
    struct rlimit rl = {262144, 262144};
    if (setrlimit(RLIMIT_NOFILE, &rl) < 0) {
        rl.rlim_cur = 65536;
        rl.rlim_max = 65536;
        setrlimit(RLIMIT_NOFILE, &rl);
    }
}

static void tune_sock(int fd, int is_tunnel) {
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    setsockopt(fd, IPPROTO_TCP, TCP_QUICKACK, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
    int idle = is_tunnel ? 15 : 30, intvl = is_tunnel ? 5 : 10, cnt = 3;
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &idle, sizeof(idle));
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &intvl, sizeof(intvl));
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &cnt, sizeof(cnt));
    if (is_tunnel) {
        unsigned int uto = 15000;
        int lowat = 131072;
        int tos = 0x10;
        setsockopt(fd, IPPROTO_TCP, TCP_USER_TIMEOUT, &uto, sizeof(uto));
        setsockopt(fd, IPPROTO_TCP, TCP_NOTSENT_LOWAT, &lowat, sizeof(lowat));
        setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, sizeof(tos));
        setsockopt(fd, IPPROTO_TCP, TCP_CONGESTION, "bbr", 3);
    }
}

static void set_fd_ev(int ep, int fd, ep_obj_t *obj, uint32_t *cur, uint32_t want) {
    if (fd < 0 || *cur == want) return;
    struct epoll_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.events = want;
    ev.data.ptr = obj;
    if (epoll_ctl(ep, EPOLL_CTL_MOD, fd, &ev) == 0) *cur = want;
}

static int queue_buf(uint8_t **buf, size_t *len, size_t *off, size_t *cap, const uint8_t *src, size_t n) {
    if (n == 0) return 0;
    if (*len == *off) { *len = 0; *off = 0; }
    if (*off > 0 && (*len - *off) + n <= *cap) {
        memmove(*buf, *buf + *off, *len - *off);
        *len -= *off;
        *off = 0;
    }
    if (*len + n > *cap) {
        size_t need = (*len - *off) + n;
        size_t ncap = (*cap == 0) ? 8192 : *cap;
        while (ncap < need) ncap *= 2;
        uint8_t *nb = (uint8_t *)malloc(ncap);
        if (!nb) return -1;
        if (*len > *off) memcpy(nb, *buf + *off, *len - *off);
        free(*buf);
        *buf = nb;
        *len -= *off;
        *off = 0;
        *cap = ncap;
    }
    memcpy(*buf + *len, src, n);
    *len += n;
    return 0;
}

static int start_nonblock_connect(const struct sockaddr_in *dst, int is_tunnel, int *ready_out) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    tune_sock(fd, is_tunnel);
    int rc = connect(fd, (const struct sockaddr *)dst, sizeof(*dst));
    if (rc == 0) { *ready_out = 1; return fd; }
    if (errno == EINPROGRESS) { *ready_out = 0; return fd; }
    close(fd);
    return -1;
}

static pool_t *pool_alloc(int fd, int state, int slot, time_t now) {
    pool_t *p = (pool_t *)calloc(1, sizeof(pool_t));
    if (!p) return NULL;
    p->obj.type = OBJ_POOL;
    p->obj.ptr = p;
    p->fd = fd;
    p->state = state;
    p->slot = slot;
    p->created = now;
    p->last_active = now;

    p->prev = g_pool_tail;
    p->next = NULL;
    if (g_pool_tail) g_pool_tail->next = p;
    else g_pool_head = p;
    g_pool_tail = p;
    if (g_is_iran) g_iran_pool_count++;
    return p;
}

static void pool_unlink_only(pool_t *p) {
    if (p->counted) {
        p->counted = 0;
        __atomic_sub_fetch(&g_stats->active_channels, 1, __ATOMIC_RELAXED);
    }
    if (g_is_iran && g_iran_pool_count > 0) g_iran_pool_count--;
    if (!g_is_iran && p->slot >= 0 && p->slot < MAX_POOL_SLOTS && g_f_slots[p->slot] == p) {
        g_f_slots[p->slot] = NULL;
    }
    if (p->prev) p->prev->next = p->next;
    else g_pool_head = p->next;
    if (p->next) p->next->prev = p->prev;
    else g_pool_tail = p->prev;
    p->prev = p->next = NULL;
}

static void pool_close(pool_t *p, int send_decoy) {
    if (!p || p->dead) return;
    p->dead = 1;
    if (send_decoy && p->fd >= 0) {
        ssize_t ig = send(p->fd, DECOY_404, sizeof(DECOY_404) - 1, MSG_NOSIGNAL);
        (void)ig;
        __atomic_add_fetch(&g_stats->decoy_hits, 1, __ATOMIC_RELAXED);
    }
    if (!g_is_iran && p->slot >= 0 && p->slot < MAX_POOL_SLOTS && g_f_slots[p->slot] == p) {
        time_t now = time(NULL);
        g_f_retry[p->slot] = (p->state == PST_READY) ? (now - 1) : (now + 1);
    }
    pool_unlink_only(p);
    if (p->fd >= 0) { close(p->fd); p->fd = -1; }
    p->next_dead = g_dead_pools;
    g_dead_pools = p;
}

static void pool_retire_promoted(pool_t *p) {
    if (!p || p->dead) return;
    p->dead = 1;
    if (!g_is_iran && p->slot >= 0 && p->slot < MAX_POOL_SLOTS && g_f_slots[p->slot] == p) {
        g_f_retry[p->slot] = 0; /* refill immediately */
    }
    pool_unlink_only(p);
    p->fd = -1; /* ownership moved to pair_t */
    p->next_dead = g_dead_pools;
    g_dead_pools = p;
}

static pair_t *pair_alloc(int a_fd, int b_fd, int b_connecting, const ks_t *tx, const ks_t *rx, time_t now) {
    pair_t *p = (pair_t *)calloc(1, sizeof(pair_t));
    if (!p) return NULL;
    p->obj_a.type = OBJ_SIDE_A; p->obj_a.ptr = p;
    p->obj_b.type = OBJ_SIDE_B; p->obj_b.ptr = p;
    p->a_fd = a_fd;
    p->b_fd = b_fd;
    p->b_connecting = b_connecting;
    if (tx) p->ks_tx = *tx;
    if (rx) p->ks_rx = *rx;
    p->last_active = now;

    p->prev = g_pair_tail;
    p->next = NULL;
    if (g_pair_tail) g_pair_tail->next = p;
    else g_pair_head = p;
    g_pair_tail = p;

    __atomic_add_fetch(&g_stats->active_conns, 1, __ATOMIC_RELAXED);
    __atomic_add_fetch(&g_stats->total_conns, 1, __ATOMIC_RELAXED);
    return p;
}

static void pair_close(pair_t *p) {
    if (!p || p->dead) return;
    p->dead = 1;
    if (p->prev) p->prev->next = p->next;
    else g_pair_head = p->next;
    if (p->next) p->next->prev = p->prev;
    else g_pair_tail = p->prev;
    p->prev = p->next = NULL;

    if (p->a_fd >= 0) { close(p->a_fd); p->a_fd = -1; }
    if (p->b_fd >= 0) { close(p->b_fd); p->b_fd = -1; }
    __atomic_sub_fetch(&g_stats->active_conns, 1, __ATOMIC_RELAXED);
    p->next_dead = g_dead_pairs;
    g_dead_pairs = p;
}

static void free_dead_all(void) {
    while (g_dead_pools) {
        pool_t *p = g_dead_pools;
        g_dead_pools = p->next_dead;
        free(p);
    }
    while (g_dead_pairs) {
        pair_t *p = g_dead_pairs;
        g_dead_pairs = p->next_dead;
        free(p->a_out);
        free(p->b_out);
        free(p);
    }
}

static void pool_flush_out(int ep, pool_t *p, time_t now) {
    if (p->dead) return;
    if (p->state == PST_CONNECTING) {
        int err = 0;
        socklen_t el = sizeof(err);
        if (getsockopt(p->fd, SOL_SOCKET, SO_ERROR, &err, &el) < 0 || err != 0) {
            pool_close(p, 0);
            return;
        }
        p->state = PST_HS_READ;
        p->last_active = now;
    }
    while (p->out_off < p->out_len) {
        ssize_t w = send(p->fd, p->out_buf + p->out_off, p->out_len - p->out_off, MSG_NOSIGNAL);
        if (w > 0) {
            p->out_off += (size_t)w;
            p->last_active = now;
        } else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            break;
        } else if (w < 0 && errno == EINTR) {
            continue;
        } else {
            pool_close(p, 0);
            return;
        }
    }
    if (p->out_off >= p->out_len) {
        p->out_off = 0;
        p->out_len = 0;
        set_fd_ev(ep, p->fd, &p->obj, &p->ev, EPOLLIN | EPOLLRDHUP);
    }
}

static void iran_pool_on_read(int ep, pool_t *p, time_t now) {
    if (p->dead) return;
    if (p->state == PST_READY) {
        /* Idle pooled socket should not send data before Iran pops it */
        uint8_t tmp[16];
        ssize_t n = recv(p->fd, tmp, sizeof(tmp), 0);
        if (n <= 0 && errno != EAGAIN && errno != EWOULDBLOCK) pool_close(p, 0);
        else if (n > 0) pool_close(p, 0);
        return;
    }

    size_t space = sizeof(p->hs_buf) - p->hs_len;
    if (space == 0) { pool_close(p, g_is_stealth); return; }
    ssize_t n = recv(p->fd, p->hs_buf + p->hs_len, space, 0);
    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) return;
        pool_close(p, 0);
        return;
    }
    if (n == 0) { pool_close(p, 0); return; }
    p->hs_len += (size_t)n;
    p->last_active = now;

    if (!g_is_stealth) {
        if (p->hs_len < 8) return;
        if (p->hs_buf[0] != 'N' || p->hs_buf[1] != 'P' || p->hs_buf[3] != 1) {
            pool_close(p, 0);
            return;
        }
        uint32_t rtok = ((uint32_t)p->hs_buf[4] << 24) | ((uint32_t)p->hs_buf[5] << 16) |
                        ((uint32_t)p->hs_buf[6] << 8)  | (uint32_t)p->hs_buf[7];
        if (rtok != g_tok32) { pool_close(p, 0); return; }
        if (p->hs_buf[2] == 'P') {
            uint8_t rep[4] = {'N', 'P', 'P', 1};
            ssize_t ig = send(p->fd, rep, 4, MSG_NOSIGNAL); (void)ig;
            pool_close(p, 0);
            return;
        }
        if (p->hs_buf[2] != 'X') { pool_close(p, 0); return; }

        uint8_t rep[4] = {'N', 'P', 'X', 1};
        memcpy(p->out_buf, rep, 4);
        p->out_len = 4; p->out_off = 0;
        p->state = PST_READY;
        p->counted = 1;
        __atomic_add_fetch(&g_stats->active_channels, 1, __ATOMIC_RELAXED);
        set_fd_ev(ep, p->fd, &p->obj, &p->ev, EPOLLIN | EPOLLOUT | EPOLLRDHUP);
        pool_flush_out(ep, p, now);
        return;
    }

    /* Stealth mode handshake + Nginx 404 anti-probing */
    if (p->hs_stage == 0) {
        if (p->hs_len >= 4) {
            if (memcmp(p->hs_buf, "GET ", 4) == 0 || memcmp(p->hs_buf, "POST", 4) == 0 ||
                memcmp(p->hs_buf, "HEAD", 4) == 0 || memcmp(p->hs_buf, "PUT ", 4) == 0) {
                pool_close(p, 1);
                return;
            }
        }
        if (p->hs_len < 25) return; /* 16 salt + 9 encrypted header */
        memcpy(p->salt, p->hs_buf, 16);
        ks_init(&p->ks_rx, g_tok64, p->salt, 0);
        ks_init(&p->ks_tx, g_tok64, p->salt, 1);
        ks_xor(&p->ks_rx, p->hs_buf + 16, 9);

        uint8_t *h = p->hs_buf + 16;
        uint8_t exp_tag[4];
        compute_tag(g_tok64, p->salt, exp_tag);
        if (h[0] != 'N' || h[1] != 'S' || h[3] != 1 ||
            (h[2] != 'X' && h[2] != 'P') ||
            memcmp(h + 4, exp_tag, 4) != 0) {
            pool_close(p, 1);
            return;
        }
        uint8_t padlen = h[8];
        if (padlen > 140) { pool_close(p, 1); return; }
        p->hs_need = 25 + (size_t)padlen;
        p->hs_stage = 1;
    }

    if (p->hs_stage == 1) {
        if (p->hs_len < p->hs_need) return;
        size_t padlen = p->hs_need - 25;
        if (padlen > 0) ks_xor(&p->ks_rx, p->hs_buf + 25, padlen);

        uint8_t cmd = p->hs_buf[18];
        if (cmd == 'P') {
            uint8_t rep[4] = {'N', 'S', 'P', 1};
            ks_xor(&p->ks_tx, rep, 4);
            ssize_t ig = send(p->fd, rep, 4, MSG_NOSIGNAL); (void)ig;
            pool_close(p, 0);
            return;
        }

        uint8_t rpad[40];
        fill_random(rpad, sizeof(rpad));
        uint8_t rplen = (uint8_t)(8 + (rpad[0] % 32));
        p->out_buf[0] = 'N'; p->out_buf[1] = 'S'; p->out_buf[2] = 'X'; p->out_buf[3] = 1;
        p->out_buf[4] = rplen;
        memcpy(p->out_buf + 5, rpad + 1, rplen);
        p->out_len = 5 + (size_t)rplen;
        p->out_off = 0;
        ks_xor(&p->ks_tx, p->out_buf, p->out_len);

        p->state = PST_READY;
        p->counted = 1;
        __atomic_add_fetch(&g_stats->active_channels, 1, __ATOMIC_RELAXED);
        set_fd_ev(ep, p->fd, &p->obj, &p->ev, EPOLLIN | EPOLLOUT | EPOLLRDHUP);
        pool_flush_out(ep, p, now);
    }
}

static void foreign_maintain_pool(int ep, int target_pool, const struct sockaddr_in *iran_dst, time_t now);

static void foreign_pool_on_read(int ep, pool_t *p, int target_pool,
                                 const struct sockaddr_in *iran_dst, time_t now) {
    if (p->dead) return;
    if (p->state == PST_HS_READ) {
        size_t space = sizeof(p->hs_buf) - p->hs_len;
        ssize_t n = recv(p->fd, p->hs_buf + p->hs_len, space, 0);
        if (n < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) return;
            pool_close(p, 0); return;
        }
        if (n == 0) { pool_close(p, 0); return; }
        p->hs_len += (size_t)n;
        p->last_active = now;

        if (!g_is_stealth) {
            if (p->hs_len < 4) return;
            if (p->hs_buf[0] != 'N' || p->hs_buf[1] != 'P' ||
                p->hs_buf[2] != 'X' || p->hs_buf[3] != 1) {
                pool_close(p, 0); return;
            }
            p->state = PST_READY;
            p->counted = 1;
            __atomic_add_fetch(&g_stats->active_channels, 1, __ATOMIC_RELAXED);
            return;
        }

        if (p->hs_stage == 0) {
            if (p->hs_len < 5) return;
            ks_xor(&p->ks_rx, p->hs_buf, 5);
            if (p->hs_buf[0] != 'N' || p->hs_buf[1] != 'S' ||
                p->hs_buf[2] != 'X' || p->hs_buf[3] != 1) {
                pool_close(p, 0); return;
            }
            uint8_t rplen = p->hs_buf[4];
            if (rplen > 128) { pool_close(p, 0); return; }
            p->hs_need = 5 + (size_t)rplen;
            p->hs_stage = 1;
        }
        if (p->hs_stage == 1) {
            if (p->hs_len < p->hs_need) return;
            size_t rplen = p->hs_need - 5;
            if (rplen > 0) ks_xor(&p->ks_rx, p->hs_buf + 5, rplen);
            p->state = PST_READY;
            p->counted = 1;
            __atomic_add_fetch(&g_stats->active_channels, 1, __ATOMIC_RELAXED);
        }
        return;
    }

    /* PST_READY: waiting for 4-byte open command [0x01, 0x00, port_hi, port_lo] + optional initial data */
    ssize_t n = recv(p->fd, g_io_buf, sizeof(g_io_buf), 0);
    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) return;
        pool_close(p, 0); return;
    }
    if (n == 0) { pool_close(p, 0); return; }
    if (g_is_stealth) ks_xor(&p->ks_rx, g_io_buf, (size_t)n);

    size_t consumed = 0;
    while (p->cmd_got < 4 && consumed < (size_t)n) {
        p->cmd_buf[p->cmd_got++] = g_io_buf[consumed++];
    }
    if (p->cmd_got < 4) return;

    if (p->cmd_buf[0] != 0x01) { pool_close(p, 0); return; }
    uint16_t dst_port = (uint16_t)((p->cmd_buf[2] << 8) | p->cmd_buf[3]);
    if (dst_port == 0) { pool_close(p, 0); return; }

    struct sockaddr_in loc;
    memset(&loc, 0, sizeof(loc));
    loc.sin_family = AF_INET;
    loc.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    loc.sin_port = htons(dst_port);

    int ready = 0;
    int lfd = start_nonblock_connect(&loc, 0, &ready);
    if (lfd < 0) { pool_close(p, 0); return; }

    int tfd = p->fd;
    ks_t tx = p->ks_tx, rx = p->ks_rx;
    pool_retire_promoted(p);

    pair_t *pr = pair_alloc(tfd, lfd, ready ? 0 : 1, &tx, &rx, now);
    if (!pr) { close(tfd); close(lfd); return; }

    size_t extra = (size_t)n - consumed;
    if (extra > 0) {
        if (queue_buf(&pr->b_out, &pr->b_out_len, &pr->b_out_off, &pr->b_out_cap,
                      g_io_buf + consumed, extra) < 0) {
            pair_close(pr);
            return;
        }
    }

    struct epoll_event ea, eb;
    memset(&ea, 0, sizeof(ea));
    memset(&eb, 0, sizeof(eb));
    ea.data.ptr = &pr->obj_a;
    ea.events = (pr->b_connecting || pr->b_out_len > 0) ? EPOLLRDHUP : (EPOLLIN | EPOLLRDHUP);
    eb.data.ptr = &pr->obj_b;
    eb.events = (pr->b_connecting || pr->b_out_len > 0) ? (EPOLLIN | EPOLLOUT | EPOLLRDHUP) : (EPOLLIN | EPOLLRDHUP);

    if (epoll_ctl(ep, EPOLL_CTL_MOD, tfd, &ea) < 0 ||
        epoll_ctl(ep, EPOLL_CTL_ADD, lfd, &eb) < 0) {
        pair_close(pr);
        return;
    }
    pr->a_ev = ea.events;
    pr->b_ev = eb.events;

    foreign_maintain_pool(ep, target_pool, iran_dst, now);
}

static void flush_side(int ep, pair_t *p, int side, time_t now) {
    if (p->dead) return;
    int dst_fd = (side == OBJ_SIDE_A) ? p->a_fd : p->b_fd;
    int src_fd = (side == OBJ_SIDE_A) ? p->b_fd : p->a_fd;
    ep_obj_t *dst_obj = (side == OBJ_SIDE_A) ? &p->obj_a : &p->obj_b;
    ep_obj_t *src_obj = (side == OBJ_SIDE_A) ? &p->obj_b : &p->obj_a;
    uint32_t *dst_ev = (side == OBJ_SIDE_A) ? &p->a_ev : &p->b_ev;
    uint32_t *src_ev = (side == OBJ_SIDE_A) ? &p->b_ev : &p->a_ev;
    uint8_t *out = (side == OBJ_SIDE_A) ? p->a_out : p->b_out;
    size_t *out_len = (side == OBJ_SIDE_A) ? &p->a_out_len : &p->b_out_len;
    size_t *out_off = (side == OBJ_SIDE_A) ? &p->a_out_off : &p->b_out_off;
    int src_eof = (side == OBJ_SIDE_A) ? p->b_eof : p->a_eof;
    int dst_eof = (side == OBJ_SIDE_A) ? p->a_eof : p->b_eof;
    int *dst_shut_wr = (side == OBJ_SIDE_A) ? &p->a_shut_wr : &p->b_shut_wr;
    uint64_t *ctr = (side == OBJ_SIDE_A) ? &g_stats->bytes_b2a : &g_stats->bytes_a2b;

    if (side == OBJ_SIDE_B && p->b_connecting) {
        int err = 0;
        socklen_t el = sizeof(err);
        if (getsockopt(dst_fd, SOL_SOCKET, SO_ERROR, &err, &el) < 0 || err != 0) {
            pair_close(p);
            return;
        }
        p->b_connecting = 0;
        p->last_active = now;
    }

    while (*out_off < *out_len) {
        ssize_t w = send(dst_fd, out + *out_off, *out_len - *out_off, MSG_NOSIGNAL);
        if (w > 0) {
            *out_off += (size_t)w;
            __atomic_add_fetch(ctr, (uint64_t)w, __ATOMIC_RELAXED);
            p->last_active = now;
        } else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            break;
        } else if (w < 0 && errno == EINTR) {
            continue;
        } else {
            pair_close(p);
            return;
        }
    }

    if (*out_off >= *out_len) {
        *out_off = 0; *out_len = 0;
        uint32_t want_dst = dst_eof ? 0 : (EPOLLIN | EPOLLRDHUP);
        set_fd_ev(ep, dst_fd, dst_obj, dst_ev, want_dst);
        if (src_eof) {
            if (!*dst_shut_wr) { shutdown(dst_fd, SHUT_WR); *dst_shut_wr = 1; }
            if (dst_eof) { pair_close(p); return; }
        } else if (src_fd >= 0) {
            set_fd_ev(ep, src_fd, src_obj, src_ev, (*src_ev) | EPOLLIN | EPOLLRDHUP);
        }
    }
}

static void relay_read(int ep, pair_t *p, int side, time_t now) {
    if (p->dead) return;
    int src_fd = (side == OBJ_SIDE_A) ? p->a_fd : p->b_fd;
    int dst_fd = (side == OBJ_SIDE_A) ? p->b_fd : p->a_fd;
    ep_obj_t *src_obj = (side == OBJ_SIDE_A) ? &p->obj_a : &p->obj_b;
    ep_obj_t *dst_obj = (side == OBJ_SIDE_A) ? &p->obj_b : &p->obj_a;
    uint32_t *src_ev = (side == OBJ_SIDE_A) ? &p->a_ev : &p->b_ev;
    uint32_t *dst_ev = (side == OBJ_SIDE_A) ? &p->b_ev : &p->a_ev;
    uint8_t **out = (side == OBJ_SIDE_A) ? &p->b_out : &p->a_out;
    size_t *out_len = (side == OBJ_SIDE_A) ? &p->b_out_len : &p->a_out_len;
    size_t *out_off = (side == OBJ_SIDE_A) ? &p->b_out_off : &p->a_out_off;
    size_t *out_cap = (side == OBJ_SIDE_A) ? &p->b_out_cap : &p->a_out_cap;
    int *src_eof = (side == OBJ_SIDE_A) ? &p->a_eof : &p->b_eof;
    int dst_eof = (side == OBJ_SIDE_A) ? p->b_eof : p->a_eof;
    int *dst_shut_wr = (side == OBJ_SIDE_A) ? &p->b_shut_wr : &p->a_shut_wr;
    uint64_t *ctr = (side == OBJ_SIDE_A) ? &g_stats->bytes_a2b : &g_stats->bytes_b2a;

    if (*out_len > *out_off || (side == OBJ_SIDE_A && p->b_connecting)) {
        set_fd_ev(ep, src_fd, src_obj, src_ev, (*src_ev) & ~(uint32_t)EPOLLIN);
        return;
    }

    ssize_t n = recv(src_fd, g_io_buf, CHUNK_SZ, 0);
    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) return;
        pair_close(p);
        return;
    }
    if (n == 0) {
        *src_eof = 1;
        p->last_active = now;
        set_fd_ev(ep, src_fd, src_obj, src_ev, (*src_ev) & ~(uint32_t)(EPOLLIN | EPOLLRDHUP));
        if (*out_len == *out_off && !(side == OBJ_SIDE_A && p->b_connecting)) {
            if (!*dst_shut_wr && dst_fd >= 0) { shutdown(dst_fd, SHUT_WR); *dst_shut_wr = 1; }
            if (dst_eof) { pair_close(p); return; }
        }
        return;
    }

    if (g_is_stealth) {
        /* Iran: A=user, B=tunnel. Foreign: A=tunnel, B=local. */
        int reading_tunnel = (g_is_iran && side == OBJ_SIDE_B) || (!g_is_iran && side == OBJ_SIDE_A);
        ks_xor(reading_tunnel ? &p->ks_rx : &p->ks_tx, g_io_buf, (size_t)n);
    }

    p->last_active = now;
    ssize_t w = send(dst_fd, g_io_buf, (size_t)n, MSG_NOSIGNAL);
    if (w < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK) w = 0;
        else { pair_close(p); return; }
    } else if (w > 0) {
        __atomic_add_fetch(ctr, (uint64_t)w, __ATOMIC_RELAXED);
    }

    if ((size_t)w < (size_t)n) {
        if (queue_buf(out, out_len, out_off, out_cap, g_io_buf + w, (size_t)(n - w)) < 0) {
            pair_close(p); return;
        }
        set_fd_ev(ep, dst_fd, dst_obj, dst_ev, (*dst_ev) | EPOLLOUT);
        set_fd_ev(ep, src_fd, src_obj, src_ev, (*src_ev) & ~(uint32_t)EPOLLIN);
    }
}

static void foreign_maintain_pool(int ep, int target_pool, const struct sockaddr_in *iran_dst, time_t now) {
    for (int i = 0; i < target_pool; i++) {
        if (g_f_slots[i] != NULL) continue;
        if (now < g_f_retry[i]) continue;

        int ready = 0;
        int fd = start_nonblock_connect(iran_dst, 1, &ready);
        if (fd < 0) { g_f_retry[i] = now + 2; continue; }

        pool_t *p = pool_alloc(fd, ready ? PST_HS_READ : PST_CONNECTING, i, now);
        if (!p) { close(fd); g_f_retry[i] = now + 2; continue; }

        if (!g_is_stealth) {
            uint8_t h[8] = {
                'N', 'P', 'X', 1,
                (uint8_t)((g_tok32 >> 24) & 0xff), (uint8_t)((g_tok32 >> 16) & 0xff),
                (uint8_t)((g_tok32 >> 8) & 0xff),  (uint8_t)(g_tok32 & 0xff)
            };
            memcpy(p->out_buf, h, 8);
            p->out_len = 8;
        } else {
            fill_random(p->salt, 16);
            ks_init(&p->ks_tx, g_tok64, p->salt, 0);
            ks_init(&p->ks_rx, g_tok64, p->salt, 1);
            uint8_t tag[4];
            compute_tag(g_tok64, p->salt, tag);
            uint8_t pad[128];
            fill_random(pad, sizeof(pad));
            uint8_t padlen = (uint8_t)(16 + (pad[0] % 96));

            memcpy(p->out_buf, p->salt, 16);
            uint8_t *h = p->out_buf + 16;
            h[0] = 'N'; h[1] = 'S'; h[2] = 'X'; h[3] = 1;
            memcpy(h + 4, tag, 4);
            h[8] = padlen;
            memcpy(h + 9, pad + 1, padlen);
            ks_xor(&p->ks_tx, h, 9 + (size_t)padlen);
            p->out_len = 25 + (size_t)padlen;
        }

        struct epoll_event ev;
        memset(&ev, 0, sizeof(ev));
        ev.data.ptr = &p->obj;
        ev.events = EPOLLIN | EPOLLOUT | EPOLLRDHUP;
        if (epoll_ctl(ep, EPOLL_CTL_ADD, fd, &ev) < 0) {
            pool_close(p, 0); g_f_retry[i] = now + 2; continue;
        }
        p->ev = ev.events;
        g_f_slots[i] = p;
        if (ready) pool_flush_out(ep, p, now);
    }
}

static pool_t *iran_pop_ready_pool(void) {
    for (pool_t *p = g_pool_head; p; p = p->next) {
        if (!p->dead && p->state == PST_READY && p->out_off == p->out_len) {
            return p;
        }
    }
    return NULL;
}

static void sweep_all(time_t now) {
    pool_t *p = g_pool_head;
    while (p) {
        pool_t *nxt = p->next;
        if (!p->dead) {
            if (p->state != PST_READY && (now - p->created) >= HS_TIMEOUT_SEC) {
                pool_close(p, 0);
            } else if (g_is_iran && p->state == PST_READY && (now - p->created) >= POOL_TTL_SEC) {
                pool_close(p, 0);
            } else if (!g_is_iran && p->state == PST_READY && (now - p->created) >= (POOL_TTL_SEC + 10)) {
                pool_close(p, 0);
            }
        }
        p = nxt;
    }

    pair_t *pr = g_pair_head;
    while (pr) {
        pair_t *nxt = pr->next;
        time_t idle = now - pr->last_active;
        if ((pr->a_eof || pr->b_eof) && idle > HALF_TIMEOUT) pair_close(pr);
        else if (idle > IDLE_TIMEOUT) pair_close(pr);
        pr = nxt;
    }
    free_dead_all();
}

static int create_listener(uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(port);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) { close(fd); return -1; }
    if (listen(fd, 8192) < 0) { close(fd); return -1; }
    return fd;
}

static int run_worker(uint16_t entry_port, uint16_t tun_port, const struct sockaddr_in *iran_dst,
                      int target_pool, int check_allow, uint32_t allow_ip) {
    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, on_signal);
    signal(SIGINT, on_signal);
    memset(g_f_slots, 0, sizeof(g_f_slots));
    memset(g_f_retry, 0, sizeof(g_f_retry));

    int ep = epoll_create1(EPOLL_CLOEXEC);
    if (ep < 0) return 2;

    int lfd_user = -1, lfd_tun = -1;
    ep_obj_t obj_user = { .type = OBJ_LISTEN_USER, .ptr = NULL };
    ep_obj_t obj_tun  = { .type = OBJ_LISTEN_TUN,  .ptr = NULL };

    if (g_is_iran) {
        lfd_user = create_listener(entry_port);
        if (lfd_user < 0) { perror("bind entry"); close(ep); return 2; }
        lfd_tun = create_listener(tun_port);
        if (lfd_tun < 0) { perror("bind tun"); close(lfd_user); close(ep); return 2; }
        struct epoll_event e1, e2;
        memset(&e1, 0, sizeof(e1)); memset(&e2, 0, sizeof(e2));
        e1.events = EPOLLIN; e1.data.ptr = &obj_user;
        e2.events = EPOLLIN; e2.data.ptr = &obj_tun;
        if (epoll_ctl(ep, EPOLL_CTL_ADD, lfd_user, &e1) < 0 ||
            epoll_ctl(ep, EPOLL_CTL_ADD, lfd_tun, &e2) < 0) {
            close(lfd_user); close(lfd_tun); close(ep); return 2;
        }
    }

    time_t last_maint = 0, last_sweep = time(NULL);
    struct epoll_event events[MAX_EVENTS];

    while (g_running) {
        time_t now = time(NULL);
        if (!g_is_iran && (now - last_maint) >= 1) {
            foreign_maintain_pool(ep, target_pool, iran_dst, now);
            last_maint = now;
        }
        if ((now - last_sweep) >= 3) {
            sweep_all(now);
            last_sweep = now;
        }

        int nfds = epoll_wait(ep, events, MAX_EVENTS, 500);
        if (nfds < 0) { if (errno == EINTR) continue; break; }
        now = time(NULL);

        for (int i = 0; i < nfds; i++) {
            ep_obj_t *obj = (ep_obj_t *)events[i].data.ptr;
            uint32_t ev = events[i].events;

            if (obj->type == OBJ_LISTEN_USER) {
                while (1) {
                    struct sockaddr_in cli;
                    socklen_t clen = sizeof(cli);
                    int cfd = accept4(lfd_user, (struct sockaddr *)&cli, &clen, SOCK_NONBLOCK | SOCK_CLOEXEC);
                    if (cfd < 0) break;

                    struct sockaddr_in orig;
                    socklen_t olen = sizeof(orig);
                    if (getsockopt(cfd, SOL_IP, SO_ORIGINAL_DST, &orig, &olen) < 0) { close(cfd); continue; }
                    uint16_t dst_port = ntohs(orig.sin_port);
                    if (dst_port == 0 || dst_port == entry_port || dst_port == tun_port) { close(cfd); continue; }

                    pool_t *pl = iran_pop_ready_pool();
                    if (!pl) { close(cfd); continue; }

                    int tfd = pl->fd;
                    ks_t tx = pl->ks_tx, rx = pl->ks_rx;
                    pool_retire_promoted(pl);

                    tune_sock(cfd, 0);
                    pair_t *pr = pair_alloc(cfd, tfd, 0, &tx, &rx, now);
                    if (!pr) { close(cfd); close(tfd); continue; }

                    uint8_t cmd[4] = { 0x01, 0x00, (uint8_t)((dst_port >> 8) & 0xff), (uint8_t)(dst_port & 0xff) };
                    if (g_is_stealth) ks_xor(&pr->ks_tx, cmd, 4);

                    int pending = 0;
                    ssize_t w = send(tfd, cmd, 4, MSG_NOSIGNAL);
                    if (w < 4) {
                        size_t sent = (w > 0) ? (size_t)w : 0;
                        if (w < 0 && errno != EAGAIN && errno != EWOULDBLOCK) { pair_close(pr); continue; }
                        if (queue_buf(&pr->b_out, &pr->b_out_len, &pr->b_out_off, &pr->b_out_cap, cmd + sent, 4 - sent) < 0) {
                            pair_close(pr); continue;
                        }
                        pending = 1;
                    }

                    struct epoll_event ea, eb;
                    memset(&ea, 0, sizeof(ea)); memset(&eb, 0, sizeof(eb));
                    ea.data.ptr = &pr->obj_a;
                    ea.events = pending ? EPOLLRDHUP : (EPOLLIN | EPOLLRDHUP);
                    eb.data.ptr = &pr->obj_b;
                    eb.events = pending ? (EPOLLIN | EPOLLOUT | EPOLLRDHUP) : (EPOLLIN | EPOLLRDHUP);
                    if (epoll_ctl(ep, EPOLL_CTL_ADD, cfd, &ea) < 0 ||
                        epoll_ctl(ep, EPOLL_CTL_MOD, tfd, &eb) < 0) {
                        pair_close(pr); continue;
                    }
                    pr->a_ev = ea.events; pr->b_ev = eb.events;
                }
            } else if (obj->type == OBJ_LISTEN_TUN) {
                while (1) {
                    struct sockaddr_in cli;
                    socklen_t clen = sizeof(cli);
                    int cfd = accept4(lfd_tun, (struct sockaddr *)&cli, &clen, SOCK_NONBLOCK | SOCK_CLOEXEC);
                    if (cfd < 0) break;
                    if (check_allow && cli.sin_addr.s_addr != allow_ip) {
                        if (g_is_stealth) {
                            ssize_t ig = send(cfd, DECOY_404, sizeof(DECOY_404) - 1, MSG_NOSIGNAL);
                            (void)ig;
                        }
                        close(cfd); continue;
                    }
                    if (g_iran_pool_count >= MAX_POOL_SLOTS * 2) { close(cfd); continue; }
                    tune_sock(cfd, 1);
                    pool_t *p = pool_alloc(cfd, PST_HS_READ, -1, now);
                    if (!p) { close(cfd); continue; }
                    struct epoll_event pev;
                    memset(&pev, 0, sizeof(pev));
                    pev.data.ptr = &p->obj;
                    pev.events = EPOLLIN | EPOLLRDHUP;
                    if (epoll_ctl(ep, EPOLL_CTL_ADD, cfd, &pev) < 0) { pool_close(p, 0); continue; }
                    p->ev = pev.events;
                }
            } else if (obj->type == OBJ_POOL) {
                pool_t *p = (pool_t *)obj->ptr;
                if (p->dead) continue;
                if (ev & EPOLLERR) { pool_close(p, 0); continue; }
                if ((ev & EPOLLOUT) && !p->dead) pool_flush_out(ep, p, now);
                if ((ev & EPOLLIN) && !p->dead) {
                    if (g_is_iran) iran_pool_on_read(ep, p, now);
                    else foreign_pool_on_read(ep, p, target_pool, iran_dst, now);
                }
                if ((ev & (EPOLLHUP | EPOLLRDHUP)) && !(ev & EPOLLIN) && !p->dead) pool_close(p, 0);
            } else if (obj->type == OBJ_SIDE_A || obj->type == OBJ_SIDE_B) {
                pair_t *pr = (pair_t *)obj->ptr;
                if (pr->dead) continue;
                if (ev & EPOLLERR) { pair_close(pr); continue; }
                if ((ev & EPOLLOUT) && !pr->dead) flush_side(ep, pr, obj->type, now);
                if ((ev & EPOLLIN) && !pr->dead) relay_read(ep, pr, obj->type, now);
                if ((ev & EPOLLHUP) && !(ev & EPOLLIN) && !pr->dead) pair_close(pr);
            }
        }
        free_dead_all();
    }

    while (g_pool_head) pool_close(g_pool_head, 0);
    while (g_pair_head) pair_close(g_pair_head);
    free_dead_all();
    if (lfd_user >= 0) close(lfd_user);
    if (lfd_tun >= 0) close(lfd_tun);
    close(ep);
    return 0;
}

static int run_ping(int is_stealth, const char *host, uint16_t port, const char *tok_str) {
    struct sockaddr_in dst;
    if (resolve_ipv4(host, port, &dst) < 0) { printf("FAIL resolve\n"); return 1; }
    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) { printf("FAIL socket\n"); return 1; }
    struct timeval tv = { .tv_sec = 3, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    int one = 1; setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));

    if (connect(fd, (struct sockaddr *)&dst, sizeof(dst)) < 0) {
        int e = errno; close(fd); printf("FAIL connect(%s)\n", strerror(e)); return 1;
    }

    if (!is_stealth) {
        uint32_t t32 = hash32(tok_str);
        uint8_t h[8] = { 'N','P','P',1, (uint8_t)(t32>>24), (uint8_t)(t32>>16), (uint8_t)(t32>>8), (uint8_t)t32 };
        if (send(fd, h, 8, MSG_NOSIGNAL) != 8) { close(fd); printf("FAIL send\n"); return 1; }
        uint8_t rep[4];
        if (recv(fd, rep, 4, MSG_WAITALL) != 4 || memcmp(rep, "NPP\x01", 4) != 0) {
            close(fd); printf("FAIL auth_or_closed\n"); return 1;
        }
    } else {
        uint64_t t64 = hash64(tok_str);
        uint8_t salt[16], tag[4], buf[64];
        fill_random(salt, 16);
        ks_t tx, rx;
        ks_init(&tx, t64, salt, 0);
        ks_init(&rx, t64, salt, 1);
        compute_tag(t64, salt, tag);
        uint8_t plen = 20;
        memcpy(buf, salt, 16);
        buf[16] = 'N'; buf[17] = 'S'; buf[18] = 'P'; buf[19] = 1;
        memcpy(buf + 20, tag, 4);
        buf[24] = plen;
        fill_random(buf + 25, plen);
        ks_xor(&tx, buf + 16, 9 + plen);
        if (send(fd, buf, 25 + plen, MSG_NOSIGNAL) != (ssize_t)(25 + plen)) {
            close(fd); printf("FAIL send\n"); return 1;
        }
        uint8_t rep[4];
        if (recv(fd, rep, 4, MSG_WAITALL) != 4) { close(fd); printf("FAIL recv\n"); return 1; }
        ks_xor(&rx, rep, 4);
        if (memcmp(rep, "NSP\x01", 4) != 0) { close(fd); printf("FAIL decoy_or_auth\n"); return 1; }
    }

    close(fd);
    clock_gettime(CLOCK_MONOTONIC, &t1);
    double ms = (t1.tv_sec - t0.tv_sec) * 1000.0 + (t1.tv_nsec - t0.tv_nsec) / 1e6;
    printf("OK %.2f ms\n", ms);
    return 0;
}

static void write_stats_file(const char *path, int workers, int target_pool) {
    char tmp[256];
    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    FILE *f = fopen(tmp, "w");
    if (!f) return;
    fprintf(f, "workers=%d\ntarget_channels=%d\nactive_channels=%llu\nactive_conns=%llu\ntotal_conns=%llu\nbytes_a2b=%llu\nbytes_b2a=%llu\ndecoy_hits=%llu\nlast_rtt_ms=0.00\n",
            workers, target_pool,
            (unsigned long long)__atomic_load_n(&g_stats->active_channels, __ATOMIC_RELAXED),
            (unsigned long long)__atomic_load_n(&g_stats->active_conns, __ATOMIC_RELAXED),
            (unsigned long long)__atomic_load_n(&g_stats->total_conns, __ATOMIC_RELAXED),
            (unsigned long long)__atomic_load_n(&g_stats->bytes_a2b, __ATOMIC_RELAXED),
            (unsigned long long)__atomic_load_n(&g_stats->bytes_b2a, __ATOMIC_RELAXED),
            (unsigned long long)__atomic_load_n(&g_stats->decoy_hits, __ATOMIC_RELAXED));
    fclose(f);
    rename(tmp, path);
}

int main(int argc, char **argv) {
    if (argc < 6) {
        fprintf(stderr, "Usage:\n"
                        "  neco-stealth iran <pool|stealth> <entry_port> <tun_port> <allow_ip> <token> <stats_file>\n"
                        "  neco-stealth foreign <pool|stealth> <iran_addr> <tun_port> <token> <stats_file> [pool_size]\n"
                        "  neco-stealth ping <pool|stealth> <iran_addr> <tun_port> <token>\n");
        return 1;
    }

    g_is_stealth = (strcmp(argv[2], "stealth") == 0);
    if (strcmp(argv[1], "ping") == 0) {
        return run_ping(g_is_stealth, argv[3], (uint16_t)atoi(argv[4]), argv[5]);
    }

    g_is_iran = (strcmp(argv[1], "iran") == 0);
    if (!g_is_iran && strcmp(argv[1], "foreign") != 0) return 1;

    uint16_t entry_port = 0, tun_port = 0;
    struct sockaddr_in iran_dst;
    memset(&iran_dst, 0, sizeof(iran_dst));
    int check_allow = 0;
    uint32_t allow_ip = 0;
    const char *stats_file = NULL;
    int total_pool = 16, workers = 1;

    if (g_is_iran) {
        if (argc < 8) return 1;
        entry_port = (uint16_t)atoi(argv[3]);
        tun_port = (uint16_t)atoi(argv[4]);
        if (strcmp(argv[5], "any") != 0 && strcmp(argv[5], "0.0.0.0") != 0) {
            struct in_addr a;
            if (inet_pton(AF_INET, argv[5], &a) == 1) { check_allow = 1; allow_ip = a.s_addr; }
        }
        g_tok64 = hash64(argv[6]); g_tok32 = hash32(argv[6]);
        stats_file = argv[7];
        total_pool = 0; workers = 1;
    } else {
        if (argc < 7) return 1;
        tun_port = (uint16_t)atoi(argv[4]);
        if (resolve_ipv4(argv[3], tun_port, &iran_dst) < 0) return 1;
        g_tok64 = hash64(argv[5]); g_tok32 = hash32(argv[5]);
        stats_file = argv[6];
        if (argc >= 8 && atoi(argv[7]) > 0) total_pool = atoi(argv[7]);
        if (total_pool < 2) total_pool = 2;
        if (total_pool > MAX_POOL_SLOTS) total_pool = MAX_POOL_SLOTS;

        int ncpu = (int)sysconf(_SC_NPROCESSORS_ONLN);
        if (ncpu < 1) ncpu = 1;
        if (ncpu > MAX_WORKERS) ncpu = MAX_WORKERS;
        workers = ncpu;
        if (workers > total_pool) workers = total_pool;
    }

    raise_fd_limit();
    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, on_signal);
    signal(SIGINT, on_signal);

    g_stats = (shared_stats_t *)mmap(NULL, sizeof(shared_stats_t),
                                     PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    if (g_stats == MAP_FAILED) return 1;
    memset(g_stats, 0, sizeof(shared_stats_t));

    pid_t pids[MAX_WORKERS];
    int w_pool[MAX_WORKERS];
    for (int i = 0; i < workers; i++) {
        w_pool[i] = g_is_iran ? 0 : ((total_pool / workers) + (i < (total_pool % workers) ? 1 : 0));
        pid_t pid = fork();
        if (pid == 0) _exit(run_worker(entry_port, tun_port, &iran_dst, w_pool[i], check_allow, allow_ip));
        pids[i] = pid;
    }

    printf("[OK] neco-stealth %s (%s) active on :%u (pool=%d, workers=%d)\n",
           g_is_iran ? "IRAN" : "FOREIGN", g_is_stealth ? "STEALTH" : "POOL",
           tun_port, total_pool, workers);
    fflush(stdout);
    write_stats_file(stats_file, workers, total_pool);

    int tick = 0;
    while (g_running) {
        sleep(1); tick++;
        int st = 0; pid_t dp;
        while ((dp = waitpid(-1, &st, WNOHANG)) > 0) {
            if (WIFEXITED(st) && WEXITSTATUS(st) == 2) { g_running = 0; break; }
            for (int i = 0; i < workers; i++) {
                if (pids[i] == dp && g_running) {
                    pid_t np = fork();
                    if (np == 0) _exit(run_worker(entry_port, tun_port, &iran_dst, w_pool[i], check_allow, allow_ip));
                    pids[i] = np;
                }
            }
        }
        if (tick % 2 == 0) write_stats_file(stats_file, workers, total_pool);
    }

    for (int i = 0; i < workers; i++) if (pids[i] > 0) kill(pids[i], SIGTERM);
    for (int i = 0; i < workers; i++) if (pids[i] > 0) waitpid(pids[i], NULL, 0);
    unlink(stats_file);
    return 0;
}

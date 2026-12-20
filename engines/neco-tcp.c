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
#include <sys/uio.h>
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

#define MUX_MAGIC_0     'N'
#define MUX_MAGIC_1     'R'
#define MUX_MAGIC_DATA  'X'
#define MUX_MAGIC_PING  'P'
#define MUX_VER         2
#define HS_REQ_LEN      8
#define HS_REP_LEN      4
#define FRAME_HDR_LEN   10

#define F_OPEN          1
#define F_DATA          2
#define F_FIN           3
#define F_RST           4
#define F_WIN           5
#define F_PING          6
#define F_PONG          7

#define OBJ_LISTEN_USER 1
#define OBJ_LISTEN_TUN  2
#define OBJ_CH          3
#define OBJ_STREAM      4

#define MAX_FRAME_LEN   32768
#define INIT_WIN        1048576
#define WIN_THRESH      262144
#define CH_HIGH_WATER   4194304
#define CH_LOW_WATER    1048576
#define CH_MAX_QUEUE    33554432
#define HASH_BUCKETS    4096
#define MAX_EVENTS      512
#define MAX_WORKERS     16
#define MAX_LOCAL_CHS   64
#define PING_INTERVAL   10
#define CH_DEAD_SEC     30
#define STREAM_IDLE     600
#define STREAM_HALF     15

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
    uint64_t last_rtt_us;
} shared_stats_t;

struct ch_s;

typedef struct stream_s {
    ep_obj_t obj;
    struct ch_s *ch;
    uint32_t id;
    int fd;
    uint32_t ev;
    int connecting;
    int local_eof;
    int remote_eof;
    int shut_wr;
    int dead;
    uint32_t send_win;
    uint32_t rx_consumed;
    time_t last_active;
    uint8_t *out_buf;
    size_t out_len;
    size_t out_off;
    size_t out_cap;
    struct stream_s *h_next;
    struct stream_s *prev;
    struct stream_s *next;
    struct stream_s *next_dead;
} stream_t;

typedef struct ch_s {
    ep_obj_t obj;
    int fd;
    uint32_t ev;
    int is_iran;
    int is_connector;
    int is_ws;
    int ws_upgraded;
    int slot;
    int connecting;
    int authed;
    int counted;
    int paused;
    int dead;
    uint32_t stream_count;
    time_t last_rx;
    time_t last_ping;
    uint32_t next_sid;
    uint8_t *raw_in;
    size_t raw_len;
    size_t raw_off;
    size_t raw_cap;
    uint8_t *in_buf;
    size_t in_len;
    size_t in_off;
    size_t in_cap;
    uint8_t *out_buf;
    size_t out_len;
    size_t out_off;
    size_t out_cap;
    stream_t **buckets;
    stream_t *s_head;
    stream_t *s_tail;
    struct ch_s *prev;
    struct ch_s *next;
    struct ch_s *next_dead;
} ch_t;

static volatile sig_atomic_t g_running = 1;
static shared_stats_t *g_stats = NULL;
static ch_t *g_ch_head = NULL;
static ch_t *g_ch_tail = NULL;
static ch_t *g_rr_cursor = NULL;
static ch_t *g_dead_chs = NULL;
static stream_t *g_dead_streams = NULL;
static ch_t *g_slots[MAX_LOCAL_CHS];
static time_t g_retry[MAX_LOCAL_CHS];
static uint8_t g_io_buf[MAX_FRAME_LEN];
static uint8_t g_ch_rx_tmp[131072];
static uint8_t g_ws_tmp[FRAME_HDR_LEN + MAX_FRAME_LEN + 16];
static char g_ws_host[256] = "localhost";
static char g_ws_path[256] = "/ws";

static void on_signal(int sig) {
    (void)sig;
    g_running = 0;
}

static uint32_t hash_token(const char *s) {
    uint32_t h = 2166136261u;
    while (*s) {
        h ^= (uint8_t)(*s++);
        h *= 16777619u;
    }
    return h;
}

static uint64_t now_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000ULL + (uint64_t)(ts.tv_nsec / 1000L);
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

static void tune_sock(int fd, int is_channel) {
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    setsockopt(fd, IPPROTO_TCP, TCP_QUICKACK, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
    int idle = is_channel ? 10 : 30;
    int intvl = is_channel ? 5 : 10;
    int cnt = 3;
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &idle, sizeof(idle));
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &intvl, sizeof(intvl));
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &cnt, sizeof(cnt));
    if (is_channel) {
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
    if (epoll_ctl(ep, EPOLL_CTL_MOD, fd, &ev) == 0) {
        *cur = want;
    }
}

static int buf_append(uint8_t **buf, size_t *len, size_t *off, size_t *cap,
                      const uint8_t *src, size_t n) {
    if (n == 0) return 0;
    if (*len == *off) {
        *len = 0;
        *off = 0;
    }
    if (*off > 0 && (*len - *off) + n <= *cap) {
        memmove(*buf, *buf + *off, *len - *off);
        *len -= *off;
        *off = 0;
    }
    if (*len + n > *cap) {
        size_t need = (*len - *off) + n;
        size_t ncap = (*cap == 0) ? 16384 : *cap;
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

static int start_nonblock_connect(const struct sockaddr_in *dst, int is_channel, int *ready_out) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    tune_sock(fd, is_channel);
    int rc = connect(fd, (const struct sockaddr *)dst, sizeof(*dst));
    if (rc == 0) {
        *ready_out = 1;
        return fd;
    }
    if (errno == EINPROGRESS) {
        *ready_out = 0;
        return fd;
    }
    close(fd);
    return -1;
}

static stream_t *ch_find_stream(ch_t *ch, uint32_t sid) {
    stream_t *s = ch->buckets[sid & (HASH_BUCKETS - 1)];
    while (s) {
        if (s->id == sid) return s;
        s = s->h_next;
    }
    return NULL;
}

static uint32_t stream_calc_ev(const stream_t *s) {
    if (s->dead || s->fd < 0) return 0;
    if (s->connecting) return EPOLLOUT | EPOLLRDHUP;
    uint32_t ev = 0;
    if (!s->local_eof && s->send_win > 0 && !s->ch->paused) {
        ev |= EPOLLIN | EPOLLRDHUP;
    }
    if (s->out_off < s->out_len) {
        ev |= EPOLLOUT;
    }
    return ev;
}

static void stream_update_ev(int ep, stream_t *s) {
    if (s->dead || s->fd < 0) return;
    set_fd_ev(ep, s->fd, &s->obj, &s->ev, stream_calc_ev(s));
}

static void ch_set_pause(int ep, ch_t *ch, int paused) {
    if (ch->dead || ch->paused == paused) return;
    ch->paused = paused;
    for (stream_t *s = ch->s_head; s; s = s->next) {
        if (!s->dead) stream_update_ev(ep, s);
    }
}

static void ch_close(ch_t *ch);

static int ch_send_raw(int ep, ch_t *ch, const uint8_t *data, size_t len) {
    if (!ch || ch->dead || ch->fd < 0) return -1;
    if (len == 0) return 0;

    if (!ch->connecting && ch->out_off == ch->out_len) {
        ssize_t w;
        do {
            w = send(ch->fd, data, len, MSG_NOSIGNAL);
        } while (w < 0 && errno == EINTR);

        if (w == (ssize_t)len) return 0;
        if (w < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
            ch_close(ch);
            return -1;
        }
        size_t sent = (w > 0) ? (size_t)w : 0;
        if (buf_append(&ch->out_buf, &ch->out_len, &ch->out_off, &ch->out_cap,
                       data + sent, len - sent) < 0) {
            ch_close(ch);
            return -1;
        }
        set_fd_ev(ep, ch->fd, &ch->obj, &ch->ev, ch->ev | EPOLLOUT);
    } else {
        if (buf_append(&ch->out_buf, &ch->out_len, &ch->out_off, &ch->out_cap, data, len) < 0) {
            ch_close(ch);
            return -1;
        }
        set_fd_ev(ep, ch->fd, &ch->obj, &ch->ev, ch->ev | EPOLLOUT);
    }

    size_t queued = ch->out_len - ch->out_off;
    if (queued > CH_MAX_QUEUE) {
        ch_close(ch);
        return -1;
    }
    if (queued >= CH_HIGH_WATER && !ch->paused) {
        ch_set_pause(ep, ch, 1);
    }
    return 0;
}

static size_t ws_build_frame(uint8_t *dst, uint8_t opcode, int masked,
                             const uint8_t *p1, size_t l1,
                             const uint8_t *p2, size_t l2) {
    size_t total = l1 + l2;
    size_t pos = 0;
    dst[pos++] = (uint8_t)(0x80 | (opcode & 0x0f));
    uint8_t mbit = masked ? 0x80 : 0x00;
    if (total < 126) {
        dst[pos++] = (uint8_t)(mbit | total);
    } else {
        dst[pos++] = (uint8_t)(mbit | 126);
        dst[pos++] = (uint8_t)((total >> 8) & 0xff);
        dst[pos++] = (uint8_t)(total & 0xff);
    }
    uint8_t mask[4] = {0, 0, 0, 0};
    if (masked) {
        uint64_t r = now_us() ^ (uint64_t)total * 2654435761ULL;
        mask[0] = (uint8_t)((r >> 24) & 0xff) | 0x01;
        mask[1] = (uint8_t)((r >> 16) & 0xff);
        mask[2] = (uint8_t)((r >> 8) & 0xff);
        mask[3] = (uint8_t)(r & 0xff);
        memcpy(dst + pos, mask, 4);
        pos += 4;
    }
    if (l1 > 0 && p1) {
        if (masked) {
            for (size_t i = 0; i < l1; i++) dst[pos + i] = p1[i] ^ mask[i & 3];
        } else {
            memcpy(dst + pos, p1, l1);
        }
        pos += l1;
    }
    if (l2 > 0 && p2) {
        if (masked) {
            for (size_t i = 0; i < l2; i++) dst[pos + i] = p2[i] ^ mask[(l1 + i) & 3];
        } else {
            memcpy(dst + pos, p2, l2);
        }
        pos += l2;
    }
    return pos;
}

static int ch_send_wire(int ep, ch_t *ch, const uint8_t *p1, size_t l1,
                        const uint8_t *p2, size_t l2) {
    if (!ch || ch->dead || ch->fd < 0) return -1;

    if (ch->is_ws) {
        size_t flen = ws_build_frame(g_ws_tmp, 0x02, ch->is_connector, p1, l1, p2, l2);
        return ch_send_raw(ep, ch, g_ws_tmp, flen);
    }

    size_t total = l1 + l2;
    if (!ch->connecting && ch->out_off == ch->out_len) {
        struct iovec iov[2];
        int iovcnt = 0;
        if (l1 > 0 && p1) { iov[iovcnt].iov_base = (void *)p1; iov[iovcnt].iov_len = l1; iovcnt++; }
        if (l2 > 0 && p2) { iov[iovcnt].iov_base = (void *)p2; iov[iovcnt].iov_len = l2; iovcnt++; }
        if (iovcnt == 0) return 0;

        ssize_t w;
        do {
            w = writev(ch->fd, iov, iovcnt);
        } while (w < 0 && errno == EINTR);

        if (w == (ssize_t)total) return 0;
        if (w < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
            ch_close(ch);
            return -1;
        }
        size_t sent = (w > 0) ? (size_t)w : 0;
        if (sent < l1) {
            if (buf_append(&ch->out_buf, &ch->out_len, &ch->out_off, &ch->out_cap, p1 + sent, l1 - sent) < 0 ||
                buf_append(&ch->out_buf, &ch->out_len, &ch->out_off, &ch->out_cap, p2, l2) < 0) {
                ch_close(ch);
                return -1;
            }
        } else {
            size_t psent = sent - l1;
            if (buf_append(&ch->out_buf, &ch->out_len, &ch->out_off, &ch->out_cap, p2 + psent, l2 - psent) < 0) {
                ch_close(ch);
                return -1;
            }
        }
        set_fd_ev(ep, ch->fd, &ch->obj, &ch->ev, ch->ev | EPOLLOUT);
    } else {
        if (buf_append(&ch->out_buf, &ch->out_len, &ch->out_off, &ch->out_cap, p1, l1) < 0 ||
            buf_append(&ch->out_buf, &ch->out_len, &ch->out_off, &ch->out_cap, p2, l2) < 0) {
            ch_close(ch);
            return -1;
        }
        set_fd_ev(ep, ch->fd, &ch->obj, &ch->ev, ch->ev | EPOLLOUT);
    }

    size_t queued = ch->out_len - ch->out_off;
    if (queued > CH_MAX_QUEUE) {
        ch_close(ch);
        return -1;
    }
    if (queued >= CH_HIGH_WATER && !ch->paused) {
        ch_set_pause(ep, ch, 1);
    }
    return 0;
}

static int ch_send_frame(int ep, ch_t *ch, uint8_t ftype, uint32_t sid,
                         const uint8_t *pay, uint32_t plen) {
    uint8_t hdr[FRAME_HDR_LEN];
    hdr[0] = ftype;
    hdr[1] = 0;
    hdr[2] = (uint8_t)((sid >> 24) & 0xff);
    hdr[3] = (uint8_t)((sid >> 16) & 0xff);
    hdr[4] = (uint8_t)((sid >> 8) & 0xff);
    hdr[5] = (uint8_t)(sid & 0xff);
    hdr[6] = (uint8_t)((plen >> 24) & 0xff);
    hdr[7] = (uint8_t)((plen >> 16) & 0xff);
    hdr[8] = (uint8_t)((plen >> 8) & 0xff);
    hdr[9] = (uint8_t)(plen & 0xff);
    return ch_send_wire(ep, ch, hdr, FRAME_HDR_LEN, pay, (size_t)plen);
}

static void ch_send_ping(int ep, ch_t *ch) {
    uint64_t t = now_us();
    uint8_t b[8];
    for (int i = 0; i < 8; i++) b[i] = (uint8_t)((t >> (56 - i * 8)) & 0xff);
    ch_send_frame(ep, ch, F_PING, 0, b, 8);
}

static stream_t *stream_alloc(ch_t *ch, uint32_t sid, int fd, int connecting, time_t now) {
    stream_t *s = (stream_t *)calloc(1, sizeof(stream_t));
    if (!s) return NULL;
    s->obj.type = OBJ_STREAM;
    s->obj.ptr = s;
    s->ch = ch;
    s->id = sid;
    s->fd = fd;
    s->connecting = connecting;
    s->send_win = INIT_WIN;
    s->last_active = now;

    uint32_t b = sid & (HASH_BUCKETS - 1);
    s->h_next = ch->buckets[b];
    ch->buckets[b] = s;

    s->prev = ch->s_tail;
    s->next = NULL;
    if (ch->s_tail) ch->s_tail->next = s;
    else ch->s_head = s;
    ch->s_tail = s;
    ch->stream_count++;

    __atomic_add_fetch(&g_stats->active_conns, 1, __ATOMIC_RELAXED);
    __atomic_add_fetch(&g_stats->total_conns, 1, __ATOMIC_RELAXED);
    return s;
}

static void stream_close(int ep, stream_t *s, int send_rst) {
    if (!s || s->dead) return;
    s->dead = 1;
    ch_t *ch = s->ch;

    uint32_t b = s->id & (HASH_BUCKETS - 1);
    stream_t **pp = &ch->buckets[b];
    while (*pp) {
        if (*pp == s) {
            *pp = s->h_next;
            break;
        }
        pp = &(*pp)->h_next;
    }
    s->h_next = NULL;

    if (s->prev) s->prev->next = s->next;
    else ch->s_head = s->next;
    if (s->next) s->next->prev = s->prev;
    else ch->s_tail = s->prev;
    s->prev = s->next = NULL;
    if (ch->stream_count > 0) ch->stream_count--;

    if (s->fd >= 0) {
        close(s->fd);
        s->fd = -1;
    }

    __atomic_sub_fetch(&g_stats->active_conns, 1, __ATOMIC_RELAXED);

    if (send_rst && ch && !ch->dead && ch->authed) {
        ch_send_frame(ep, ch, F_RST, s->id, NULL, 0);
    }

    s->next_dead = g_dead_streams;
    g_dead_streams = s;
}

static ch_t *ch_alloc(int fd, int is_iran, int is_connector, int is_ws,
                      int slot, int connecting, time_t now) {
    ch_t *ch = (ch_t *)calloc(1, sizeof(ch_t));
    if (!ch) return NULL;
    ch->buckets = (stream_t **)calloc(HASH_BUCKETS, sizeof(stream_t *));
    ch->in_cap = 262144;
    ch->in_buf = (uint8_t *)malloc(ch->in_cap);
    if (!ch->buckets || !ch->in_buf) {
        free(ch->buckets);
        free(ch->in_buf);
        free(ch);
        return NULL;
    }
    if (is_ws) {
        ch->raw_cap = 262144;
        ch->raw_in = (uint8_t *)malloc(ch->raw_cap);
        if (!ch->raw_in) {
            free(ch->buckets);
            free(ch->in_buf);
            free(ch);
            return NULL;
        }
    }
    ch->obj.type = OBJ_CH;
    ch->obj.ptr = ch;
    ch->fd = fd;
    ch->is_iran = is_iran;
    ch->is_connector = is_connector;
    ch->is_ws = is_ws;
    ch->ws_upgraded = is_ws ? 0 : 1;
    ch->slot = slot;
    ch->connecting = connecting;
    ch->last_rx = now;
    ch->last_ping = now;
    ch->next_sid = 1;

    ch->prev = g_ch_tail;
    ch->next = NULL;
    if (g_ch_tail) g_ch_tail->next = ch;
    else g_ch_head = ch;
    g_ch_tail = ch;
    return ch;
}

static void ch_close(ch_t *ch) {
    if (!ch || ch->dead) return;
    ch->dead = 1;

    if (g_rr_cursor == ch) g_rr_cursor = ch->next;

    if (ch->counted) {
        ch->counted = 0;
        __atomic_sub_fetch(&g_stats->active_channels, 1, __ATOMIC_RELAXED);
    }

    if (ch->is_connector && ch->slot >= 0 && ch->slot < MAX_LOCAL_CHS) {
        if (g_slots[ch->slot] == ch) {
            g_slots[ch->slot] = NULL;
            time_t now = time(NULL);
            g_retry[ch->slot] = ch->authed ? (now - 1) : (now + 1);
        }
    }

    if (ch->fd >= 0) {
        close(ch->fd);
        ch->fd = -1;
    }

    while (ch->s_head) stream_close(-1, ch->s_head, 0);

    if (ch->prev) ch->prev->next = ch->next;
    else g_ch_head = ch->next;
    if (ch->next) ch->next->prev = ch->prev;
    else g_ch_tail = ch->prev;
    ch->prev = ch->next = NULL;

    ch->next_dead = g_dead_chs;
    g_dead_chs = ch;
}

static void free_dead_all(void) {
    while (g_dead_streams) {
        stream_t *s = g_dead_streams;
        g_dead_streams = s->next_dead;
        free(s->out_buf);
        free(s);
    }
    while (g_dead_chs) {
        ch_t *ch = g_dead_chs;
        g_dead_chs = ch->next_dead;
        free(ch->buckets);
        free(ch->raw_in);
        free(ch->in_buf);
        free(ch->out_buf);
        free(ch);
    }
}

static void ch_send_win_if_needed(int ep, stream_t *s) {
    if (s->dead || s->ch->dead || s->remote_eof) return;
    if (s->rx_consumed >= WIN_THRESH) {
        uint32_t c = s->rx_consumed;
        s->rx_consumed = 0;
        uint8_t b[4] = {
            (uint8_t)((c >> 24) & 0xff), (uint8_t)((c >> 16) & 0xff),
            (uint8_t)((c >> 8) & 0xff),  (uint8_t)(c & 0xff)
        };
        ch_send_frame(ep, s->ch, F_WIN, s->id, b, 4);
    }
}

static void stream_on_frame_data(int ep, stream_t *s, const uint8_t *pay, uint32_t len, time_t now) {
    if (s->dead || s->ch->dead || len == 0) return;
    s->last_active = now;
    uint64_t *ctr = s->ch->is_iran ? &g_stats->bytes_b2a : &g_stats->bytes_a2b;

    if (!s->connecting && s->out_off == s->out_len) {
        ssize_t w;
        do {
            w = send(s->fd, pay, len, MSG_NOSIGNAL);
        } while (w < 0 && errno == EINTR);

        if (w < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) w = 0;
            else { stream_close(ep, s, 1); return; }
        } else if (w > 0) {
            s->rx_consumed += (uint32_t)w;
            __atomic_add_fetch(ctr, (uint64_t)w, __ATOMIC_RELAXED);
        }
        if ((size_t)w < (size_t)len) {
            if (buf_append(&s->out_buf, &s->out_len, &s->out_off, &s->out_cap,
                           pay + w, (size_t)len - (size_t)w) < 0) {
                stream_close(ep, s, 1);
                return;
            }
        }
    } else {
        if (buf_append(&s->out_buf, &s->out_len, &s->out_off, &s->out_cap, pay, len) < 0) {
            stream_close(ep, s, 1);
            return;
        }
    }

    if ((s->out_len - s->out_off) > (size_t)INIT_WIN * 2) {
        stream_close(ep, s, 1);
        return;
    }

    ch_send_win_if_needed(ep, s);
    if (!s->dead && !s->ch->dead) stream_update_ev(ep, s);
}

static void stream_flush_out(int ep, stream_t *s, time_t now) {
    if (s->dead || s->ch->dead) return;
    uint64_t *ctr = s->ch->is_iran ? &g_stats->bytes_b2a : &g_stats->bytes_a2b;

    if (s->connecting) {
        int err = 0;
        socklen_t el = sizeof(err);
        if (getsockopt(s->fd, SOL_SOCKET, SO_ERROR, &err, &el) < 0 || err != 0) {
            stream_close(ep, s, 1);
            return;
        }
        s->connecting = 0;
        s->last_active = now;
    }

    while (s->out_off < s->out_len) {
        ssize_t w = send(s->fd, s->out_buf + s->out_off, s->out_len - s->out_off, MSG_NOSIGNAL);
        if (w > 0) {
            s->out_off += (size_t)w;
            s->rx_consumed += (uint32_t)w;
            s->last_active = now;
            __atomic_add_fetch(ctr, (uint64_t)w, __ATOMIC_RELAXED);
        } else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            break;
        } else if (w < 0 && errno == EINTR) {
            continue;
        } else {
            stream_close(ep, s, 1);
            return;
        }
    }

    if (s->out_off >= s->out_len) {
        s->out_off = 0;
        s->out_len = 0;
        if (s->out_cap > 131072) {
            free(s->out_buf);
            s->out_buf = NULL;
            s->out_cap = 0;
        }
    }

    ch_send_win_if_needed(ep, s);
    if (s->dead || s->ch->dead) return;

    if (s->out_off == s->out_len && s->remote_eof) {
        if (!s->shut_wr) {
            shutdown(s->fd, SHUT_WR);
            s->shut_wr = 1;
        }
        if (s->local_eof) {
            stream_close(ep, s, 0);
            return;
        }
    }

    stream_update_ev(ep, s);
}

static void stream_on_read(int ep, stream_t *s, time_t now) {
    if (s->dead || s->ch->dead) return;
    if (s->local_eof || s->send_win == 0 || s->ch->paused) {
        stream_update_ev(ep, s);
        return;
    }

    uint64_t *ctr = s->ch->is_iran ? &g_stats->bytes_a2b : &g_stats->bytes_b2a;

    for (int frames = 0; frames < 4; frames++) {
        if (s->dead || s->ch->dead || s->local_eof || s->send_win == 0 || s->ch->paused) break;
        size_t want = s->send_win < MAX_FRAME_LEN ? (size_t)s->send_win : (size_t)MAX_FRAME_LEN;
        ssize_t n = recv(s->fd, g_io_buf, want, 0);
        if (n < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            if (errno == EINTR) continue;
            stream_close(ep, s, 1);
            return;
        }
        if (n == 0) {
            s->local_eof = 1;
            s->last_active = now;
            ch_send_frame(ep, s->ch, F_FIN, s->id, NULL, 0);
            if (!s->dead && !s->ch->dead) {
                if (s->remote_eof && s->out_off == s->out_len) stream_close(ep, s, 0);
                else stream_update_ev(ep, s);
            }
            return;
        }

        s->last_active = now;
        s->send_win -= (uint32_t)n;
        __atomic_add_fetch(ctr, (uint64_t)n, __ATOMIC_RELAXED);

        if (ch_send_frame(ep, s->ch, F_DATA, s->id, g_io_buf, (uint32_t)n) < 0) return;
        if ((size_t)n < want) break;
    }

    if (!s->dead && !s->ch->dead) stream_update_ev(ep, s);
}

static void ch_flush_out(int ep, ch_t *ch, time_t now) {
    if (ch->dead) return;
    if (ch->connecting) {
        int err = 0;
        socklen_t el = sizeof(err);
        if (getsockopt(ch->fd, SOL_SOCKET, SO_ERROR, &err, &el) < 0 || err != 0) {
            ch_close(ch);
            return;
        }
        ch->connecting = 0;
        ch->last_rx = now;
    }

    while (ch->out_off < ch->out_len) {
        ssize_t w = send(ch->fd, ch->out_buf + ch->out_off, ch->out_len - ch->out_off, MSG_NOSIGNAL);
        if (w > 0) {
            ch->out_off += (size_t)w;
        } else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            break;
        } else if (w < 0 && errno == EINTR) {
            continue;
        } else {
            ch_close(ch);
            return;
        }
    }

    if (ch->out_off >= ch->out_len) {
        ch->out_off = 0;
        ch->out_len = 0;
        if (ch->out_cap > 524288) {
            free(ch->out_buf);
            ch->out_buf = NULL;
            ch->out_cap = 0;
        }
        set_fd_ev(ep, ch->fd, &ch->obj, &ch->ev, EPOLLIN | EPOLLRDHUP);
    }

    if (ch->paused && (ch->out_len - ch->out_off) <= CH_LOW_WATER) {
        ch_set_pause(ep, ch, 0);
    }
}

static int ws_process_raw(int ep, ch_t *ch, uint32_t token, time_t now) {
    if (!ch->ws_upgraded) {
        size_t avail = ch->raw_len - ch->raw_off;
        if (avail > 8192) {
            ch_close(ch);
            return -1;
        }
        uint8_t *p = ch->raw_in + ch->raw_off;
        uint8_t *end = NULL;
        for (size_t i = 0; i + 3 < avail; i++) {
            if (p[i] == '\r' && p[i + 1] == '\n' && p[i + 2] == '\r' && p[i + 3] == '\n') {
                end = p + i + 4;
                break;
            }
        }
        if (!end) return 0;

        size_t hdr_len = (size_t)(end - p);
        char req[8193];
        memcpy(req, p, hdr_len);
        req[hdr_len] = '\0';
        ch->raw_off += hdr_len;

        if (ch->is_connector) {
            if (!strstr(req, " 101 ")) {
                ch_close(ch);
                return -1;
            }
            ch->ws_upgraded = 1;
            uint8_t hs[HS_REQ_LEN] = {
                MUX_MAGIC_0, MUX_MAGIC_1, MUX_MAGIC_DATA, MUX_VER,
                (uint8_t)((token >> 24) & 0xff), (uint8_t)((token >> 16) & 0xff),
                (uint8_t)((token >> 8) & 0xff),  (uint8_t)(token & 0xff)
            };
            if (ch_send_wire(ep, ch, hs, HS_REQ_LEN, NULL, 0) < 0) return -1;
        } else {
            if (strncmp(req, "GET ", 4) != 0 || !strcasestr(req, "websocket")) {
                ch_close(ch);
                return -1;
            }
            if (g_ws_path[0] == '/' && strcmp(g_ws_path, "/") != 0) {
                char *sp = strchr(req + 4, ' ');
                if (!sp) { ch_close(ch); return -1; }
                size_t rplen = (size_t)(sp - (req + 4));
                if (rplen != strlen(g_ws_path) || memcmp(req + 4, g_ws_path, rplen) != 0) {
                    ch_close(ch);
                    return -1;
                }
            }
            const char *rep =
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\n"
                "Connection: Upgrade\r\n"
                "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n";
            if (ch_send_raw(ep, ch, (const uint8_t *)rep, strlen(rep)) < 0) return -1;
            ch->ws_upgraded = 1;
            ch_flush_out(ep, ch, now);
            if (ch->dead) return -1;
        }
    }

    while (!ch->dead) {
        size_t avail = ch->raw_len - ch->raw_off;
        if (avail < 2) break;
        uint8_t *p = ch->raw_in + ch->raw_off;
        uint8_t opcode = p[0] & 0x0f;
        int masked = (p[1] & 0x80) ? 1 : 0;
        uint64_t plen = p[1] & 0x7f;
        size_t hlen = 2;

        if (plen == 126) {
            if (avail < 4) break;
            plen = ((uint64_t)p[2] << 8) | p[3];
            hlen = 4;
        } else if (plen == 127) {
            if (avail < 10) break;
            plen = 0;
            for (int k = 0; k < 8; k++) plen = (plen << 8) | p[2 + k];
            hlen = 10;
        }
        if (plen > (MAX_FRAME_LEN + FRAME_HDR_LEN + 64)) {
            ch_close(ch);
            return -1;
        }
        if (masked) hlen += 4;
        if (avail < hlen + (size_t)plen) break;

        uint8_t *pay = p + hlen;
        if (masked) {
            const uint8_t *m = p + hlen - 4;
            for (size_t i = 0; i < (size_t)plen; i++) pay[i] ^= m[i & 3];
        }

        if (opcode == 0x08) {
            ch_close(ch);
            return -1;
        } else if (opcode == 0x09) {
            size_t flen = ws_build_frame(g_ws_tmp, 0x0a, ch->is_connector, pay, (size_t)plen, NULL, 0);
            if (ch_send_raw(ep, ch, g_ws_tmp, flen) < 0) return -1;
        } else if (opcode == 0x01 || opcode == 0x02 || opcode == 0x00) {
            if (buf_append(&ch->in_buf, &ch->in_len, &ch->in_off, &ch->in_cap, pay, (size_t)plen) < 0) {
                ch_close(ch);
                return -1;
            }
        }
        ch->raw_off += hlen + (size_t)plen;
    }

    if (!ch->dead && ch->raw_off > 0) {
        if (ch->raw_off == ch->raw_len) {
            ch->raw_off = 0;
            ch->raw_len = 0;
        } else if (ch->raw_off > 65536) {
            memmove(ch->raw_in, ch->raw_in + ch->raw_off, ch->raw_len - ch->raw_off);
            ch->raw_len -= ch->raw_off;
            ch->raw_off = 0;
        }
    }
    return 0;
}

static void ch_on_read(int ep, ch_t *ch, uint32_t token, time_t now) {
    if (ch->dead) return;

    int got_any = 0;
    for (int r = 0; r < 4; r++) {
        ssize_t n = recv(ch->fd, g_ch_rx_tmp, sizeof(g_ch_rx_tmp), 0);
        if (n < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            if (errno == EINTR) continue;
            ch_close(ch);
            return;
        }
        if (n == 0) {
            ch_close(ch);
            return;
        }
        got_any = 1;
        if (ch->is_ws) {
            if (buf_append(&ch->raw_in, &ch->raw_len, &ch->raw_off, &ch->raw_cap, g_ch_rx_tmp, (size_t)n) < 0) {
                ch_close(ch);
                return;
            }
        } else {
            if (buf_append(&ch->in_buf, &ch->in_len, &ch->in_off, &ch->in_cap, g_ch_rx_tmp, (size_t)n) < 0) {
                ch_close(ch);
                return;
            }
        }
        ch->last_rx = now;
        if ((size_t)n < sizeof(g_ch_rx_tmp)) break;
    }
    if (!got_any) return;

    int one = 1;
    setsockopt(ch->fd, IPPROTO_TCP, TCP_QUICKACK, &one, sizeof(one));

    if (ch->is_ws) {
        if (ws_process_raw(ep, ch, token, now) < 0 || ch->dead) return;
    }

    if (!ch->authed) {
        size_t avail = ch->in_len - ch->in_off;
        uint8_t *p = ch->in_buf + ch->in_off;
        if (ch->is_connector) {
            if (avail < HS_REP_LEN) return;
            if (p[0] != MUX_MAGIC_0 || p[1] != MUX_MAGIC_1 ||
                p[2] != MUX_MAGIC_DATA || p[3] != MUX_VER) {
                ch_close(ch);
                return;
            }
            ch->in_off += HS_REP_LEN;
            ch->authed = 1;
            ch->counted = 1;
            __atomic_add_fetch(&g_stats->active_channels, 1, __ATOMIC_RELAXED);
            ch->last_ping = now;
            ch_send_ping(ep, ch);
            if (ch->dead) return;
        } else {
            if (avail < HS_REQ_LEN) return;
            if (p[0] != MUX_MAGIC_0 || p[1] != MUX_MAGIC_1 || p[3] != MUX_VER) {
                ch_close(ch);
                return;
            }
            uint32_t rtok = ((uint32_t)p[4] << 24) | ((uint32_t)p[5] << 16) |
                            ((uint32_t)p[6] << 8)  | (uint32_t)p[7];
            if (rtok != token) {
                ch_close(ch);
                return;
            }
            if (p[2] == MUX_MAGIC_PING) {
                uint8_t rep[4] = {MUX_MAGIC_0, MUX_MAGIC_1, MUX_MAGIC_PING, MUX_VER};
                ch_send_wire(ep, ch, rep, 4, NULL, 0);
                ch_flush_out(ep, ch, now);
                ch_close(ch);
                return;
            }
            if (p[2] != MUX_MAGIC_DATA) {
                ch_close(ch);
                return;
            }
            ch->in_off += HS_REQ_LEN;
            ch->authed = 1;
            ch->counted = 1;
            __atomic_add_fetch(&g_stats->active_channels, 1, __ATOMIC_RELAXED);

            uint8_t rep[4] = {MUX_MAGIC_0, MUX_MAGIC_1, MUX_MAGIC_DATA, MUX_VER};
            if (ch_send_wire(ep, ch, rep, 4, NULL, 0) < 0) return;
            ch_flush_out(ep, ch, now);
            if (ch->dead) return;
        }
    }

    while (!ch->dead && (ch->in_len - ch->in_off) >= FRAME_HDR_LEN) {
        uint8_t *hdr = ch->in_buf + ch->in_off;
        uint8_t ftype = hdr[0];
        uint32_t sid = ((uint32_t)hdr[2] << 24) | ((uint32_t)hdr[3] << 16) |
                       ((uint32_t)hdr[4] << 8)  | (uint32_t)hdr[5];
        uint32_t flen = ((uint32_t)hdr[6] << 24) | ((uint32_t)hdr[7] << 16) |
                        ((uint32_t)hdr[8] << 8)  | (uint32_t)hdr[9];
        if (flen > MAX_FRAME_LEN) {
            ch_close(ch);
            return;
        }
        if ((ch->in_len - ch->in_off) < FRAME_HDR_LEN + (size_t)flen) break;

        const uint8_t *pay = hdr + FRAME_HDR_LEN;
        ch->in_off += FRAME_HDR_LEN + (size_t)flen;

        if (ftype == F_OPEN) {
            if (ch->is_iran || flen != 2 || sid == 0) {
                ch_send_frame(ep, ch, F_RST, sid, NULL, 0);
                continue;
            }
            uint16_t dst_port = (uint16_t)((pay[0] << 8) | pay[1]);
            if (dst_port == 0 || ch_find_stream(ch, sid) != NULL) {
                ch_send_frame(ep, ch, F_RST, sid, NULL, 0);
                continue;
            }
            struct sockaddr_in loc;
            memset(&loc, 0, sizeof(loc));
            loc.sin_family = AF_INET;
            loc.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            loc.sin_port = htons(dst_port);

            int ready = 0;
            int lfd = start_nonblock_connect(&loc, 0, &ready);
            if (lfd < 0) {
                ch_send_frame(ep, ch, F_RST, sid, NULL, 0);
                continue;
            }
            stream_t *s = stream_alloc(ch, sid, lfd, ready ? 0 : 1, now);
            if (!s) {
                close(lfd);
                ch_send_frame(ep, ch, F_RST, sid, NULL, 0);
                continue;
            }
            struct epoll_event sev;
            memset(&sev, 0, sizeof(sev));
            sev.data.ptr = &s->obj;
            sev.events = stream_calc_ev(s);
            if (epoll_ctl(ep, EPOLL_CTL_ADD, lfd, &sev) < 0) {
                stream_close(ep, s, 1);
                continue;
            }
            s->ev = sev.events;
        } else if (ftype == F_DATA) {
            stream_t *s = ch_find_stream(ch, sid);
            if (s && !s->dead) stream_on_frame_data(ep, s, pay, flen, now);
        } else if (ftype == F_FIN) {
            stream_t *s = ch_find_stream(ch, sid);
            if (s && !s->dead) {
                s->remote_eof = 1;
                s->last_active = now;
                if (!s->connecting && s->out_off == s->out_len) {
                    if (!s->shut_wr) { shutdown(s->fd, SHUT_WR); s->shut_wr = 1; }
                    if (s->local_eof) stream_close(ep, s, 0);
                }
            }
        } else if (ftype == F_RST) {
            stream_t *s = ch_find_stream(ch, sid);
            if (s && !s->dead) stream_close(ep, s, 0);
        } else if (ftype == F_WIN) {
            if (flen == 4) {
                uint32_t credit = ((uint32_t)pay[0] << 24) | ((uint32_t)pay[1] << 16) |
                                  ((uint32_t)pay[2] << 8)  | (uint32_t)pay[3];
                stream_t *s = ch_find_stream(ch, sid);
                if (s && !s->dead) {
                    s->send_win += credit;
                    s->last_active = now;
                    stream_update_ev(ep, s);
                }
            }
        } else if (ftype == F_PING) {
            ch_send_frame(ep, ch, F_PONG, 0, (flen <= 16 ? pay : NULL), (flen <= 16 ? flen : 0));
        } else if (ftype == F_PONG) {
            if (flen == 8) {
                uint64_t t0 = 0;
                for (int i = 0; i < 8; i++) t0 = (t0 << 8) | pay[i];
                uint64_t cur = now_us();
                if (cur >= t0 && (cur - t0) < 30000000ULL) {
                    __atomic_store_n(&g_stats->last_rtt_us, cur - t0, __ATOMIC_RELAXED);
                }
            }
        }
    }

    if (!ch->dead && ch->in_off > 0) {
        if (ch->in_off == ch->in_len) {
            ch->in_off = 0;
            ch->in_len = 0;
        } else if (ch->in_off > 65536) {
            memmove(ch->in_buf, ch->in_buf + ch->in_off, ch->in_len - ch->in_off);
            ch->in_len -= ch->in_off;
            ch->in_off = 0;
        }
    }
}

static void foreign_maintain_channels(int ep, int is_ws, int my_channels,
                                      const struct sockaddr_in *iran_dst,
                                      uint32_t token, time_t now) {
    for (int i = 0; i < my_channels; i++) {
        if (g_slots[i] != NULL) continue;
        if (now < g_retry[i]) continue;

        int ready = 0;
        int fd = start_nonblock_connect(iran_dst, 1, &ready);
        if (fd < 0) {
            g_retry[i] = now + 2;
            continue;
        }

        ch_t *ch = ch_alloc(fd, 0, 1, is_ws, i, ready ? 0 : 1, now);
        if (!ch) {
            close(fd);
            g_retry[i] = now + 2;
            continue;
        }

        if (is_ws) {
            char req[1024];
            int rlen = snprintf(req, sizeof(req),
                "GET %s HTTP/1.1\r\n"
                "Host: %s\r\n"
                "Upgrade: websocket\r\n"
                "Connection: Upgrade\r\n"
                "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
                "Sec-WebSocket-Version: 13\r\n\r\n",
                g_ws_path, g_ws_host);
            if (buf_append(&ch->out_buf, &ch->out_len, &ch->out_off, &ch->out_cap,
                           (const uint8_t *)req, (size_t)rlen) < 0) {
                ch_close(ch);
                g_retry[i] = now + 2;
                continue;
            }
        } else {
            uint8_t hs[HS_REQ_LEN] = {
                MUX_MAGIC_0, MUX_MAGIC_1, MUX_MAGIC_DATA, MUX_VER,
                (uint8_t)((token >> 24) & 0xff), (uint8_t)((token >> 16) & 0xff),
                (uint8_t)((token >> 8) & 0xff),  (uint8_t)(token & 0xff)
            };
            if (buf_append(&ch->out_buf, &ch->out_len, &ch->out_off, &ch->out_cap, hs, HS_REQ_LEN) < 0) {
                ch_close(ch);
                g_retry[i] = now + 2;
                continue;
            }
        }

        struct epoll_event ev;
        memset(&ev, 0, sizeof(ev));
        ev.data.ptr = &ch->obj;
        ev.events = EPOLLIN | EPOLLOUT | EPOLLRDHUP;
        if (epoll_ctl(ep, EPOLL_CTL_ADD, fd, &ev) < 0) {
            ch_close(ch);
            g_retry[i] = now + 2;
            continue;
        }
        ch->ev = ev.events;
        g_slots[i] = ch;
        if (ready) ch_flush_out(ep, ch, now);
    }
}

static ch_t *iran_pick_channel(void) {
    if (!g_ch_head) return NULL;
    ch_t *start = g_rr_cursor ? g_rr_cursor : g_ch_head;
    ch_t *best = NULL;
    uint64_t best_score = UINT64_MAX;

    for (int pass = 0; pass < 2; pass++) {
        ch_t *c = start;
        do {
            if (!c->dead && c->authed && (pass == 1 || !c->paused)) {
                uint64_t q = (uint64_t)(c->out_len - c->out_off);
                uint64_t score = q + (uint64_t)c->stream_count * 4096ULL;
                if (score < best_score) {
                    best_score = score;
                    best = c;
                    if (score == 0) break;
                }
            }
            c = c->next ? c->next : g_ch_head;
        } while (c != start);
        if (best) break;
    }

    if (best) g_rr_cursor = best->next ? best->next : g_ch_head;
    return best;
}

static uint32_t iran_next_sid(ch_t *ch) {
    for (int tries = 0; tries < 1024; tries++) {
        uint32_t sid = ch->next_sid++;
        if (ch->next_sid == 0 || ch->next_sid >= 0x7fffffffU) ch->next_sid = 1;
        if (sid != 0 && ch_find_stream(ch, sid) == NULL) return sid;
    }
    return 0;
}

static void sweep_worker(int ep, time_t now) {
    ch_t *ch = g_ch_head;
    while (ch) {
        ch_t *nxt_ch = ch->next;
        if (!ch->dead) {
            time_t rx_age = now - ch->last_rx;
            if (!ch->authed && rx_age >= 12) {
                ch_close(ch);
            } else if (rx_age >= CH_DEAD_SEC) {
                ch_close(ch);
            } else {
                if (ch->is_connector && ch->authed && (now - ch->last_ping) >= PING_INTERVAL) {
                    ch->last_ping = now;
                    ch_send_ping(ep, ch);
                }
                stream_t *s = ch->s_head;
                while (s && !ch->dead) {
                    stream_t *nxt_s = s->next;
                    time_t idle = now - s->last_active;
                    if ((s->local_eof || s->remote_eof) && idle > STREAM_HALF) {
                        stream_close(ep, s, 1);
                    } else if (idle > STREAM_IDLE) {
                        stream_close(ep, s, 1);
                    }
                    s = nxt_s;
                }
            }
        }
        ch = nxt_ch;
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

static int run_worker(int is_iran, int is_ws, uint16_t entry_port, uint16_t tun_port,
                      const struct sockaddr_in *iran_dst, int my_channels,
                      int check_allow, uint32_t allow_ip, uint32_t token) {
    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, on_signal);
    signal(SIGINT, on_signal);

    memset(g_slots, 0, sizeof(g_slots));
    memset(g_retry, 0, sizeof(g_retry));

    int ep = epoll_create1(EPOLL_CLOEXEC);
    if (ep < 0) return 2;

    int lfd_user = -1, lfd_tun = -1;
    ep_obj_t obj_user = { .type = OBJ_LISTEN_USER, .ptr = NULL };
    ep_obj_t obj_tun  = { .type = OBJ_LISTEN_TUN,  .ptr = NULL };

    if (is_iran) {
        lfd_user = create_listener(entry_port);
        if (lfd_user < 0) { perror("bind entry_port"); close(ep); return 2; }
        lfd_tun = create_listener(tun_port);
        if (lfd_tun < 0) { perror("bind tun_port"); close(lfd_user); close(ep); return 2; }

        struct epoll_event ev1, ev2;
        memset(&ev1, 0, sizeof(ev1));
        memset(&ev2, 0, sizeof(ev2));
        ev1.events = EPOLLIN; ev1.data.ptr = &obj_user;
        ev2.events = EPOLLIN; ev2.data.ptr = &obj_tun;
        if (epoll_ctl(ep, EPOLL_CTL_ADD, lfd_user, &ev1) < 0 ||
            epoll_ctl(ep, EPOLL_CTL_ADD, lfd_tun, &ev2) < 0) {
            close(lfd_user); close(lfd_tun); close(ep); return 2;
        }
    }

    time_t last_maint = 0;
    time_t last_sweep = time(NULL);
    struct epoll_event events[MAX_EVENTS];

    while (g_running) {
        time_t now = time(NULL);
        if (!is_iran && (now - last_maint) >= 1) {
            foreign_maintain_channels(ep, is_ws, my_channels, iran_dst, token, now);
            last_maint = now;
        }
        if ((now - last_sweep) >= 4) {
            sweep_worker(ep, now);
            last_sweep = now;
        }

        int nfds = epoll_wait(ep, events, MAX_EVENTS, 1000);
        if (nfds < 0) {
            if (errno == EINTR) continue;
            break;
        }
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

                    ch_t *ch = iran_pick_channel();
                    if (!ch) { close(cfd); continue; }
                    uint32_t sid = iran_next_sid(ch);
                    if (sid == 0) { close(cfd); continue; }

                    tune_sock(cfd, 0);
                    stream_t *s = stream_alloc(ch, sid, cfd, 0, now);
                    if (!s) { close(cfd); continue; }

                    struct epoll_event sev;
                    memset(&sev, 0, sizeof(sev));
                    sev.data.ptr = &s->obj;
                    sev.events = stream_calc_ev(s);
                    if (epoll_ctl(ep, EPOLL_CTL_ADD, cfd, &sev) < 0) { stream_close(ep, s, 0); continue; }
                    s->ev = sev.events;

                    uint8_t pbuf[2] = { (uint8_t)((dst_port >> 8) & 0xff), (uint8_t)(dst_port & 0xff) };
                    ch_send_frame(ep, ch, F_OPEN, sid, pbuf, 2);
                }
            } else if (obj->type == OBJ_LISTEN_TUN) {
                while (1) {
                    struct sockaddr_in cli;
                    socklen_t clen = sizeof(cli);
                    int cfd = accept4(lfd_tun, (struct sockaddr *)&cli, &clen, SOCK_NONBLOCK | SOCK_CLOEXEC);
                    if (cfd < 0) break;

                    if (check_allow && cli.sin_addr.s_addr != allow_ip) { close(cfd); continue; }
                    tune_sock(cfd, 1);
                    ch_t *ch = ch_alloc(cfd, 1, 0, is_ws, -1, 0, now);
                    if (!ch) { close(cfd); continue; }

                    struct epoll_event cev;
                    memset(&cev, 0, sizeof(cev));
                    cev.data.ptr = &ch->obj;
                    cev.events = EPOLLIN | EPOLLRDHUP;
                    if (epoll_ctl(ep, EPOLL_CTL_ADD, cfd, &cev) < 0) { ch_close(ch); continue; }
                    ch->ev = cev.events;
                }
            } else if (obj->type == OBJ_CH) {
                ch_t *ch = (ch_t *)obj->ptr;
                if (ch->dead) continue;
                if (ev & EPOLLERR) { ch_close(ch); continue; }
                if ((ev & EPOLLOUT) && !ch->dead) ch_flush_out(ep, ch, now);
                if ((ev & EPOLLIN) && !ch->dead) ch_on_read(ep, ch, token, now);
                if ((ev & (EPOLLHUP | EPOLLRDHUP)) && !(ev & EPOLLIN) && !ch->dead) ch_close(ch);
            } else if (obj->type == OBJ_STREAM) {
                stream_t *s = (stream_t *)obj->ptr;
                if (s->dead || s->ch->dead) continue;
                if (ev & EPOLLERR) { stream_close(ep, s, 1); continue; }
                if ((ev & EPOLLOUT) && !s->dead && !s->ch->dead) stream_flush_out(ep, s, now);
                if ((ev & EPOLLIN) && !s->dead && !s->ch->dead) stream_on_read(ep, s, now);
                if ((ev & EPOLLHUP) && !(ev & EPOLLIN) && !s->dead && !s->ch->dead) stream_close(ep, s, 1);
            }
        }
        free_dead_all();
    }

    while (g_ch_head) ch_close(g_ch_head);
    free_dead_all();
    if (lfd_user >= 0) close(lfd_user);
    if (lfd_tun >= 0) close(lfd_tun);
    close(ep);
    return 0;
}

static int run_ping(int is_ws, const char *host, uint16_t port, uint32_t token) {
    struct sockaddr_in dst;
    if (resolve_ipv4(host, port, &dst) < 0) {
        printf("FAIL resolve\n");
        return 1;
    }

    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) { printf("FAIL socket\n"); return 1; }
    struct timeval tv = { .tv_sec = 3, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));

    if (connect(fd, (struct sockaddr *)&dst, sizeof(dst)) < 0) {
        int e = errno;
        close(fd);
        printf("FAIL connect(%s)\n", strerror(e));
        return 1;
    }

    if (is_ws) {
        char req[1024];
        int rlen = snprintf(req, sizeof(req),
            "GET %s HTTP/1.1\r\n"
            "Host: %s\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n",
            g_ws_path, g_ws_host);
        if (send(fd, req, (size_t)rlen, MSG_NOSIGNAL) != rlen) {
            close(fd); printf("FAIL ws_req\n"); return 1;
        }
        char rbuf[1024];
        size_t got = 0;
        int upgraded = 0;
        while (got < sizeof(rbuf) - 1) {
            ssize_t n = recv(fd, rbuf + got, 1, 0);
            if (n <= 0) break;
            got += (size_t)n;
            rbuf[got] = '\0';
            if (got >= 4 && strcmp(rbuf + got - 4, "\r\n\r\n") == 0) {
                if (strstr(rbuf, " 101 ")) upgraded = 1;
                break;
            }
        }
        if (!upgraded) { close(fd); printf("FAIL ws_upgrade\n"); return 1; }
    }

    uint8_t h[HS_REQ_LEN] = {
        MUX_MAGIC_0, MUX_MAGIC_1, MUX_MAGIC_PING, MUX_VER,
        (uint8_t)((token >> 24) & 0xff), (uint8_t)((token >> 16) & 0xff),
        (uint8_t)((token >> 8) & 0xff),  (uint8_t)(token & 0xff)
    };

    if (is_ws) {
        size_t flen = ws_build_frame(g_ws_tmp, 0x02, 1, h, HS_REQ_LEN, NULL, 0);
        if (send(fd, g_ws_tmp, flen, MSG_NOSIGNAL) != (ssize_t)flen) {
            close(fd); printf("FAIL ws_send\n"); return 1;
        }
        uint8_t wh[2];
        if (recv(fd, wh, 2, MSG_WAITALL) != 2 || (wh[1] & 0x7f) != 4) {
            close(fd); printf("FAIL ws_rep_hdr\n"); return 1;
        }
        uint8_t rep[4];
        if (recv(fd, rep, 4, MSG_WAITALL) != 4 ||
            rep[0] != MUX_MAGIC_0 || rep[1] != MUX_MAGIC_1 ||
            rep[2] != MUX_MAGIC_PING || rep[3] != MUX_VER) {
            close(fd); printf("FAIL auth_or_closed\n"); return 1;
        }
    } else {
        if (send(fd, h, HS_REQ_LEN, MSG_NOSIGNAL) != HS_REQ_LEN) {
            close(fd); printf("FAIL send\n"); return 1;
        }
        uint8_t rep[4];
        ssize_t n = recv(fd, rep, 4, MSG_WAITALL);
        if (n != 4 || rep[0] != MUX_MAGIC_0 || rep[1] != MUX_MAGIC_1 ||
            rep[2] != MUX_MAGIC_PING || rep[3] != MUX_VER) {
            close(fd); printf("FAIL auth_or_closed\n"); return 1;
        }
    }

    close(fd);
    clock_gettime(CLOCK_MONOTONIC, &t1);
    double ms = (t1.tv_sec - t0.tv_sec) * 1000.0 + (t1.tv_nsec - t0.tv_nsec) / 1e6;
    printf("OK %.2f ms\n", ms);
    return 0;
}

static void write_stats_file(const char *path, int workers, int target_channels) {
    char tmp[256];
    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    FILE *f = fopen(tmp, "w");
    if (!f) return;
    uint64_t rtt_us = __atomic_load_n(&g_stats->last_rtt_us, __ATOMIC_RELAXED);
    fprintf(f, "workers=%d\ntarget_channels=%d\nactive_channels=%llu\nactive_conns=%llu\ntotal_conns=%llu\nbytes_a2b=%llu\nbytes_b2a=%llu\nlast_rtt_ms=%.2f\n",
            workers,
            target_channels,
            (unsigned long long)__atomic_load_n(&g_stats->active_channels, __ATOMIC_RELAXED),
            (unsigned long long)__atomic_load_n(&g_stats->active_conns, __ATOMIC_RELAXED),
            (unsigned long long)__atomic_load_n(&g_stats->total_conns, __ATOMIC_RELAXED),
            (unsigned long long)__atomic_load_n(&g_stats->bytes_a2b, __ATOMIC_RELAXED),
            (unsigned long long)__atomic_load_n(&g_stats->bytes_b2a, __ATOMIC_RELAXED),
            (double)rtt_us / 1000.0);
    fclose(f);
    rename(tmp, path);
}

int main(int argc, char **argv) {
    if (argc < 6) {
        fprintf(stderr, "Usage:\n"
                        "  neco-tcp iran <tcp|ws> <entry_port> <tun_port> <allow_ip> <token> <stats_file> [ws_path]\n"
                        "  neco-tcp foreign <tcp|ws> <iran_addr> <tun_port> <token> <stats_file> [channels] [ws_host] [ws_path]\n"
                        "  neco-tcp ping <tcp|ws> <iran_addr> <tun_port> <token> [ws_host] [ws_path]\n");
        return 1;
    }

    int is_ws = (strcmp(argv[2], "ws") == 0);

    if (strcmp(argv[1], "ping") == 0) {
        if (argc >= 7 && argv[6][0]) snprintf(g_ws_host, sizeof(g_ws_host), "%s", argv[6]);
        else snprintf(g_ws_host, sizeof(g_ws_host), "%s", argv[3]);
        if (argc >= 8 && argv[7][0]) snprintf(g_ws_path, sizeof(g_ws_path), "%s", argv[7]);
        return run_ping(is_ws, argv[3], (uint16_t)atoi(argv[4]), hash_token(argv[5]));
    }

    int is_iran = (strcmp(argv[1], "iran") == 0);
    if (!is_iran && strcmp(argv[1], "foreign") != 0) return 1;

    uint16_t entry_port = 0, tun_port = 0;
    struct sockaddr_in iran_dst;
    memset(&iran_dst, 0, sizeof(iran_dst));
    int check_allow = 0;
    uint32_t allow_ip = 0;
    uint32_t token = 0;
    const char *stats_file = NULL;
    int total_channels = 8;
    int workers = 1;

    if (is_iran) {
        if (argc < 8) return 1;
        entry_port = (uint16_t)atoi(argv[3]);
        tun_port = (uint16_t)atoi(argv[4]);
        if (strcmp(argv[5], "any") != 0 && strcmp(argv[5], "0.0.0.0") != 0) {
            struct in_addr a;
            if (inet_pton(AF_INET, argv[5], &a) == 1) {
                check_allow = 1;
                allow_ip = a.s_addr;
            }
        }
        token = hash_token(argv[6]);
        stats_file = argv[7];
        if (argc >= 9 && argv[8][0]) snprintf(g_ws_path, sizeof(g_ws_path), "%s", argv[8]);
        total_channels = 0;
        workers = 1;
    } else {
        if (argc < 7) return 1;
        tun_port = (uint16_t)atoi(argv[4]);
        if (resolve_ipv4(argv[3], tun_port, &iran_dst) < 0) {
            fprintf(stderr, "[!] Failed to resolve %s\n", argv[3]);
            return 1;
        }
        token = hash_token(argv[5]);
        stats_file = argv[6];
        if (argc >= 8 && atoi(argv[7]) > 0) total_channels = atoi(argv[7]);
        if (argc >= 9 && argv[8][0]) snprintf(g_ws_host, sizeof(g_ws_host), "%s", argv[8]);
        else snprintf(g_ws_host, sizeof(g_ws_host), "%s", argv[3]);
        if (argc >= 10 && argv[9][0]) snprintf(g_ws_path, sizeof(g_ws_path), "%s", argv[9]);

        if (total_channels < 1) total_channels = 1;
        if (total_channels > MAX_LOCAL_CHS) total_channels = MAX_LOCAL_CHS;

        int ncpu = (int)sysconf(_SC_NPROCESSORS_ONLN);
        if (ncpu < 1) ncpu = 1;
        if (ncpu > 8) ncpu = 8;
        workers = ncpu;
        if (workers > total_channels) workers = total_channels;
        if (workers > MAX_WORKERS) workers = MAX_WORKERS;
    }

    raise_fd_limit();
    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, on_signal);
    signal(SIGINT, on_signal);

    g_stats = (shared_stats_t *)mmap(NULL, sizeof(shared_stats_t),
                                     PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    if (g_stats == MAP_FAILED) { perror("mmap"); return 1; }
    memset(g_stats, 0, sizeof(shared_stats_t));

    pid_t pids[MAX_WORKERS];
    int w_ch[MAX_WORKERS];
    for (int i = 0; i < workers; i++) {
        w_ch[i] = is_iran ? 0 : ((total_channels / workers) + (i < (total_channels % workers) ? 1 : 0));
        pid_t pid = fork();
        if (pid == 0) {
            _exit(run_worker(is_iran, is_ws, entry_port, tun_port, &iran_dst,
                             w_ch[i], check_allow, allow_ip, token));
        }
        pids[i] = pid;
    }

    printf("[OK] neco-tcp %s %s active on :%u (%d ch / %d workers)\n",
           is_iran ? "IRAN" : "FOREIGN", is_ws ? "WS-MUX" : "TCP-MUX",
           tun_port, total_channels, workers);
    fflush(stdout);
    write_stats_file(stats_file, workers, total_channels);

    int tick = 0;
    while (g_running) {
        sleep(1);
        tick++;
        int st = 0;
        pid_t dead_pid;
        while ((dead_pid = waitpid(-1, &st, WNOHANG)) > 0) {
            if (WIFEXITED(st) && WEXITSTATUS(st) == 2) {
                fprintf(stderr, "[!] Worker failed to bind port %u/%u\n", entry_port, tun_port);
                g_running = 0;
                break;
            }
            for (int i = 0; i < workers; i++) {
                if (pids[i] == dead_pid && g_running) {
                    pid_t np = fork();
                    if (np == 0) {
                        _exit(run_worker(is_iran, is_ws, entry_port, tun_port, &iran_dst,
                                         w_ch[i], check_allow, allow_ip, token));
                    }
                    pids[i] = np;
                }
            }
        }
        if (tick % 2 == 0) write_stats_file(stats_file, workers, total_channels);
    }

    for (int i = 0; i < workers; i++) if (pids[i] > 0) kill(pids[i], SIGTERM);
    for (int i = 0; i < workers; i++) if (pids[i] > 0) waitpid(pids[i], NULL, 0);
    unlink(stats_file);
    return 0;
}

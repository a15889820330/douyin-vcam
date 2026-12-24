/*
 * DouyinAudio.dylib
 *
 * Independent PC-audio module for SideStore Douyin.
 *
 * It receives 48 kHz, stereo, 16-bit PCM over UDP from the companion Windows
 * sender and mixes it into Douyin's LiveStreamAudioCapture microphone buffer.
 * The microphone is preserved; audio is added rather than replaced.
 *
 * The module has no dependency on DouyinVCam's audio implementation.  VCam is
 * still loaded for video, but its "声音内录" switch should be left OFF so the
 * PC audio is not duplicated.
 */

typedef unsigned long size_t;
typedef long ssize_t;
typedef unsigned short mode_t;
typedef unsigned long ulong;
typedef unsigned char u8;
typedef unsigned short u16;
typedef unsigned int u32;
typedef unsigned long long u64;

extern char *getenv(const char *name);
extern int open(const char *path, int flags, ...);
extern ssize_t read(int fd, void *buf, size_t count);
extern ssize_t write(int fd, const void *buf, size_t count);
extern int close(int fd);
extern int mkdir(const char *path, mode_t mode);
extern unsigned int sleep(unsigned int seconds);
extern int usleep(unsigned int microseconds);

extern void *objc_getClass(const char *name);
extern void *sel_registerName(const char *name);
extern void *class_getInstanceMethod(void *cls, void *sel);
extern void *method_setImplementation(void *method, void *imp);
extern const char *method_getTypeEncoding(void *method);

typedef void *audio_pthread_t;
extern int pthread_create(audio_pthread_t *thread, const void *attr,
                          void *(*start_routine)(void *), void *arg);
extern int pthread_detach(audio_pthread_t thread);

struct in_addr {
    u32 s_addr;
};

struct sockaddr {
    u8 sa_len;
    u8 sa_family;
    char sa_data[14];
};

struct sockaddr_in {
    u8 sin_len;
    u8 sin_family;
    u16 sin_port;
    struct in_addr sin_addr;
    char sin_zero[8];
};

extern int socket(int domain, int type, int protocol);
extern int bind(int sockfd, const struct sockaddr *addr, u32 addrlen);
extern ssize_t recvfrom(int sockfd, void *buf, size_t len, int flags,
                        struct sockaddr *src_addr, u32 *addrlen);
extern int setsockopt(int sockfd, int level, int optname,
                      const void *optval, u32 optlen);

#define AF_INET 2
#define SOCK_DGRAM 2
#define SOL_SOCKET 0xffff
#define SO_REUSEADDR 0x0004
#define SO_RCVBUF 0x1002

#define AUDIO_PORT 19876
#define AUDIO_MAGIC0 'D'
#define AUDIO_MAGIC1 'Y'
#define AUDIO_MAGIC2 'A'
#define AUDIO_MAGIC3 '1'

#define RING_FRAMES 96000UL
#define MAX_MIX_FRAMES 2048UL

#define O_RDONLY 0x0000
#define O_WRONLY 0x0001
#define O_CREAT  0x0200
#define O_APPEND 0x0008

static int g_fd = -1;
static char g_log_path[1024];
static volatile int g_log_lock;

static size_t c_len(const char *s) {
    size_t n = 0;
    while (s[n] != 0) n++;
    return n;
}

static char *c_copy(char *dst, const char *src) {
    while (*src != 0) {
        *dst++ = *src++;
    }
    return dst;
}

static int c_streq(const char *a, const char *b) {
    if (a == 0 || b == 0) return 0;
    while (*a != 0 && *b != 0) {
        if (*a != *b) return 0;
        a++;
        b++;
    }
    return *a == *b;
}

static void log_lock(void) {
    while (__sync_lock_test_and_set(&g_log_lock, 1) != 0) {
    }
}

static void log_unlock(void) {
    __sync_lock_release(&g_log_lock);
}

static void log_raw(const char *s) {
    if (g_fd >= 0 && s != 0) {
        (void)write(g_fd, s, c_len(s));
    }
}

static void log_signed(long long v) {
    char buf[32];
    int n = 0;
    unsigned long long u;

    if (v < 0) {
        log_raw("-");
        u = (unsigned long long)(-(v + 1)) + 1ULL;
    } else {
        u = (unsigned long long)v;
    }
    if (u == 0) {
        log_raw("0");
        return;
    }
    while (u > 0) {
        buf[n++] = (char)('0' + (int)(u % 10ULL));
        u /= 10ULL;
    }
    while (n > 0) {
        char one[2];
        one[0] = buf[--n];
        one[1] = 0;
        log_raw(one);
    }
}

static void log_event(const char *label) {
    log_lock();
    log_raw("[audio] ");
    log_raw(label);
    log_raw("\n");
    log_unlock();
}

static void log_event_int(const char *label, long long value) {
    log_lock();
    log_raw("[audio] ");
    log_raw(label);
    log_raw("=");
    log_signed(value);
    log_raw("\n");
    log_unlock();
}

static void audio_open_log(void) {
    const char *tmp = getenv("TMPDIR");
    size_t len;

    if (tmp == 0 || tmp[0] == 0) {
        tmp = getenv("HOME");
    }
    if (tmp == 0 || tmp[0] == 0) {
        return;
    }
    if (c_len(tmp) + 64 >= sizeof(g_log_path)) {
        return;
    }
    c_copy(g_log_path, tmp);
    len = c_len(g_log_path);
    while (len > 1 && g_log_path[len - 1] == '/') {
        len--;
    }
    g_log_path[len] = 0;
    if (len >= 4 &&
        g_log_path[len - 4] == '/' &&
        g_log_path[len - 3] == 't' &&
        g_log_path[len - 2] == 'm' &&
        g_log_path[len - 1] == 'p') {
        len -= 4;
        g_log_path[len] = 0;
    }
    if (len == 0 || c_len(g_log_path) + 28 >= sizeof(g_log_path)) {
        return;
    }
    c_copy(g_log_path + c_len(g_log_path), "/Documents/douinyaudio.log");
    g_fd = open(g_log_path, O_WRONLY | O_CREAT | O_APPEND, 0644);
}

static u16 bswap16(u16 v) {
    return (u16)((v << 8) | (v >> 8));
}

static u16 get16(const u8 *p) {
    return (u16)((u16)p[0] | ((u16)p[1] << 8));
}

static u32 get32(const u8 *p) {
    return (u32)p[0] | ((u32)p[1] << 8) |
           ((u32)p[2] << 16) | ((u32)p[3] << 24);
}

/* ------------------------------------------------------------------------- */
/* PC audio ring buffer (stereo 16-bit at 48 kHz)                            */

static short g_ring[RING_FRAMES * 2UL];
static unsigned long g_ring_read;
static unsigned long g_ring_write;
static unsigned long g_ring_count;
static volatile int g_ring_lock;

static void ring_lock(void) {
    while (__sync_lock_test_and_set(&g_ring_lock, 1) != 0) {
    }
}

static void ring_unlock(void) {
    __sync_lock_release(&g_ring_lock);
}

static void ring_append(const short *samples, unsigned long frames) {
    unsigned long i;

    if (frames == 0 || samples == 0) {
        return;
    }
    ring_lock();
    if (frames > RING_FRAMES) {
        samples += (frames - RING_FRAMES) * 2UL;
        frames = RING_FRAMES;
    }
    while (g_ring_count + frames > RING_FRAMES) {
        g_ring_read = (g_ring_read + 1UL) % RING_FRAMES;
        g_ring_count--;
    }
    for (i = 0; i < frames; i++) {
        g_ring[g_ring_write * 2UL] = samples[i * 2UL];
        g_ring[g_ring_write * 2UL + 1UL] = samples[i * 2UL + 1UL];
        g_ring_write = (g_ring_write + 1UL) % RING_FRAMES;
        g_ring_count++;
    }
    /*
     * Keep roughly 60-100 ms in the buffer.  This absorbs normal Wi-Fi jitter
     * without allowing long-term latency to grow.
     */
    if (g_ring_count > 4800UL) {
        unsigned long drop = g_ring_count - 2880UL;
        g_ring_read = (g_ring_read + drop) % RING_FRAMES;
        g_ring_count -= drop;
    }
    ring_unlock();
}

static unsigned long ring_consume(short *dst, unsigned long frames) {
    unsigned long i;

    ring_lock();
    if (frames > g_ring_count) {
        frames = g_ring_count;
    }
    for (i = 0; i < frames; i++) {
        dst[i * 2UL] = g_ring[g_ring_read * 2UL];
        dst[i * 2UL + 1UL] = g_ring[g_ring_read * 2UL + 1UL];
        g_ring_read = (g_ring_read + 1UL) % RING_FRAMES;
        g_ring_count--;
    }
    ring_unlock();
    return frames;
}

/* ------------------------------------------------------------------------- */
/* UDP receiver                                                              */

static void *audio_net_thread(void *unused) {
    int fd;
    struct sockaddr_in addr;
    unsigned char buf[4096];
    unsigned long packets = 0;
    unsigned long bad = 0;
    (void)unused;

    fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) {
        log_event("udp socket failed");
        return 0;
    }
    {
        int one = 1;
        int rcvbuf = 512 * 1024;
        (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        (void)setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf));
    }
    {
        size_t i;
        unsigned char *p = (unsigned char *)&addr;
        for (i = 0; i < sizeof(addr); i++) p[i] = 0;
    }
    addr.sin_len = (u8)sizeof(addr);
    addr.sin_family = AF_INET;
    addr.sin_port = bswap16((u16)AUDIO_PORT);
    addr.sin_addr.s_addr = 0;

    if (bind(fd, (const struct sockaddr *)&addr, (u32)sizeof(addr)) != 0) {
        log_event("udp bind failed");
        (void)close(fd);
        return 0;
    }
    log_event_int("udp listening port", AUDIO_PORT);

    for (;;) {
        struct sockaddr_in from;
        u32 fromlen = (u32)sizeof(from);
        ssize_t n = recvfrom(fd, buf, sizeof(buf), 0,
                             (struct sockaddr *)&from, &fromlen);
        if (n < 20) {
            bad++;
            continue;
        }
        if (buf[0] != AUDIO_MAGIC0 || buf[1] != AUDIO_MAGIC1 ||
            buf[2] != AUDIO_MAGIC2 || buf[3] != AUDIO_MAGIC3) {
            bad++;
            continue;
        }
        {
            u32 seq = get32(buf + 4);
            u32 sample_rate = get32(buf + 8);
            u16 channels = get16(buf + 12);
            u16 bits = get16(buf + 14);
            u32 data_size = get32(buf + 16);
            if (sample_rate != 48000 || channels != 2 || bits != 16 ||
                data_size == 0 || data_size % 4 != 0 ||
                (ssize_t)(data_size + 20) > n) {
                bad++;
                continue;
            }
            packets++;
            ring_append((const short *)(buf + 20), (unsigned long)(data_size / 4UL));
            if (packets <= 5 || (packets % 500UL) == 0) {
                log_lock();
                log_raw("[audio] pc packet seq=");
                log_signed((long long)seq);
                log_raw(" bytes=");
                log_signed((long long)data_size);
                log_raw(" ring=");
                log_signed((long long)g_ring_count);
                log_raw("\n");
                log_unlock();
            }
        }
        if (bad == 500) {
            log_event("udp invalid packets");
        }
    }
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Objective-C method hooking                                               */

typedef struct {
    void *sel;
    void *orig;
    const char *label;
} AudioHook;

typedef void (*VoidIMP)(void *self, void *sel);
typedef void (*BoolIMP)(void *self, void *sel, int value);
typedef void (*PushBufferIMP)(void *self, void *sel, void *buffer,
                              unsigned long bytes, int sampleRate, int channels,
                              int bitsPerSample, long long timestamp);

static AudioHook g_noarg[8];
static int g_noarg_n;
static AudioHook g_bool[4];
static int g_bool_n;
static void *g_push_sel;
static void *g_push_orig;
static int g_bad_format_logged;
static void *g_enable_push_sel;
static void *g_enable_push_orig;
static volatile unsigned long g_push_calls;
static volatile void *g_watch_self;
static volatile int g_watch_active;
static volatile int g_watch_ticks;

static AudioHook *find_audio_hook(AudioHook *entries, int count, void *sel) {
    int i;
    for (i = 0; i < count; i++) {
        if (entries[i].sel == sel) {
            return &entries[i];
        }
    }
    return 0;
}

static void hook_noarg(void *self, void *sel) {
    AudioHook *e = find_audio_hook(g_noarg, g_noarg_n, sel);
    if (e == 0) {
        return;
    }
    log_event(e->label);
    if (e->orig != 0) {
        ((VoidIMP)e->orig)(self, sel);
    }
    if (c_streq(e->label, "LS.start") ||
        c_streq(e->label, "LS.privStart")) {
        g_push_calls = 0;
        g_watch_self = self;
        g_watch_ticks = 15;
        g_watch_active = 1;
    } else if (c_streq(e->label, "LS.stop") ||
               c_streq(e->label, "LS.privStop")) {
        g_watch_active = 0;
        g_watch_self = 0;
    }
}

static void hook_bool(void *self, void *sel, int value) {
    AudioHook *e = find_audio_hook(g_bool, g_bool_n, sel);
    if (e == 0) {
        return;
    }
    log_lock();
    log_raw("[audio] ");
    log_raw(e->label);
    log_raw("=");
    log_signed(value);
    log_raw("\n");
    log_unlock();
    if (e->orig != 0) {
        ((BoolIMP)e->orig)(self, sel, value);
    }
}

static void hook_push(void *self, void *sel, void *buffer,
                      unsigned long bytes, int sampleRate, int channels,
                      int bitsPerSample, long long timestamp) {
    unsigned long frames;
    unsigned long got;
    unsigned long i;
    static unsigned long mixed_calls;
    static unsigned long last_logged;
    short pcm[MAX_MIX_FRAMES * 2UL];
    short *native;

    g_push_calls++;
    frames = 0;
    if (buffer != 0 && channels > 0 && bitsPerSample == 16 &&
        sampleRate > 0 && bytes >= (unsigned long)channels * 2UL) {
        frames = bytes / ((unsigned long)channels * 2UL);
    }

    if (sampleRate == 48000 && bitsPerSample == 16 &&
        (channels == 1 || channels == 2) &&
        frames > 0 && frames <= MAX_MIX_FRAMES) {
        got = ring_consume(pcm, frames);
        if (got > 0) {
            native = (short *)buffer;
            for (i = 0; i < got; i++) {
                int left = (int)pcm[i * 2UL];
                int right = (int)pcm[i * 2UL + 1UL];
                if (channels == 2) {
                    unsigned long base = i * 2UL;
                    int mixed_l = (int)native[base] + (left * 3) / 4;
                    int mixed_r = (int)native[base + 1UL] + (right * 3) / 4;
                    if (mixed_l > 32767) mixed_l = 32767;
                    if (mixed_l < -32768) mixed_l = -32768;
                    if (mixed_r > 32767) mixed_r = 32767;
                    if (mixed_r < -32768) mixed_r = -32768;
                    native[base] = (short)mixed_l;
                    native[base + 1UL] = (short)mixed_r;
                } else {
                    int mono = (left + right) / 2;
                    int mixed = (int)native[i] + (mono * 3) / 4;
                    if (mixed > 32767) mixed = 32767;
                    if (mixed < -32768) mixed = -32768;
                    native[i] = (short)mixed;
                }
            }
            mixed_calls++;
            if (mixed_calls <= 5 || (mixed_calls - last_logged) >= 500UL) {
                last_logged = mixed_calls;
                log_lock();
                log_raw("[audio] mixed frames=");
                log_signed((long long)got);
                log_raw(" calls=");
                log_signed((long long)mixed_calls);
                log_raw("\n");
                log_unlock();
            }
        }
    } else if (!g_bad_format_logged && frames > 0) {
        g_bad_format_logged = 1;
        log_lock();
        log_raw("[audio] unsupported native format sr=");
        log_signed(sampleRate);
        log_raw(" ch=");
        log_signed(channels);
        log_raw(" bits=");
        log_signed(bitsPerSample);
        log_raw("\n");
        log_unlock();
    }

    if (g_push_orig != 0) {
        ((PushBufferIMP)g_push_orig)(self, sel, buffer, bytes, sampleRate,
                                     channels, bitsPerSample, timestamp);
    }
}

static void reg_noarg(void *cls, const char *name, const char *label) {
    void *sel = sel_registerName(name);
    void *m = class_getInstanceMethod(cls, sel);
    if (m == 0 || g_noarg_n >= 8) {
        return;
    }
    g_noarg[g_noarg_n].sel = sel;
    g_noarg[g_noarg_n].orig = method_setImplementation(m, (void *)hook_noarg);
    g_noarg[g_noarg_n].label = label;
    g_noarg_n++;
}

static void reg_bool(void *cls, const char *name, const char *label) {
    void *sel = sel_registerName(name);
    void *m = class_getInstanceMethod(cls, sel);
    if (m == 0 || g_bool_n >= 4) {
        return;
    }
    g_bool[g_bool_n].sel = sel;
    g_bool[g_bool_n].orig = method_setImplementation(m, (void *)hook_bool);
    g_bool[g_bool_n].label = label;
    g_bool_n++;
}

static void audio_setup(void) {
    void *ls;
    const char *type;

    log_event("init hook");
    ls = objc_getClass("LiveStreamAudioCapture");
    if (ls == 0) {
        log_event("LiveStreamAudioCapture missing");
        return;
    }
    log_event("LiveStreamAudioCapture found");

    reg_noarg(ls, "startAudioCapture", "LS.start");
    reg_noarg(ls, "stopAudioCapture", "LS.stop");
    reg_noarg(ls, "aweprivavcy_audio_startAudioCapture", "LS.privStart");
    reg_noarg(ls, "aweprivavcy_audio_stopAudioCapture", "LS.privStop");
    reg_bool(ls, "enableAudioPushStream:", "LS.enablePush");
    {
        void *esel = sel_registerName("enableAudioPushStream:");
        AudioHook *eh = find_audio_hook(g_bool, g_bool_n, esel);
        if (eh != 0) {
            g_enable_push_sel = eh->sel;
            g_enable_push_orig = eh->orig;
        }
    }

    g_push_sel = sel_registerName(
        "pushAudioBuffer:andDataLen:sampleRate:channels:andBitsPerSample:timestamp:");
    {
        void *m = class_getInstanceMethod(ls, g_push_sel);
        if (m == 0) {
            log_event("pushAudioBuffer missing");
            return;
        }
        type = method_getTypeEncoding(m);
        if (type == 0 ||
            type[0] != 'v' ||
            method_getTypeEncoding(m) == 0) {
            log_event("pushAudioBuffer type unavailable");
            return;
        }
        if (type[0] != 'v' || type[1] != '5' || type[2] != '2') {
            log_event("pushAudioBuffer type mismatch");
            return;
        }
        g_push_orig = method_setImplementation(m, (void *)hook_push);
        log_event("pushAudioBuffer hooked");
    }
}

static void *audio_delayed_setup(void *unused) {
    (void)unused;
    sleep(3);
    audio_setup();
    return 0;
}

/*
 * When VCam's "声音内录" is off, some builds stop enabling the external
 * push stream entirely.  If LiveStreamAudioCapture starts but no native
 * pushAudioBuffer arrives within 3 seconds, enable the push stream through
 * the original enableAudioPushStream: implementation.  If native pushes are
 * already present this watcher does nothing, so it cannot duplicate audio.
 */
static void *audio_watch_thread(void *unused) {
    (void)unused;
    for (;;) {
        usleep(200000);
        if (g_watch_active != 0 && g_watch_self != 0) {
            if (g_push_calls > 0) {
                g_watch_active = 0;
                log_event("native push observed");
            } else if (--g_watch_ticks <= 0) {
                void *self = (void *)g_watch_self;
                g_watch_active = 0;
                if (g_enable_push_orig != 0) {
                    log_event("no native push, enabling push stream");
                    ((BoolIMP)g_enable_push_orig)(self, g_enable_push_sel, 1);
                } else {
                    log_event("enableAudioPushStream unavailable");
                }
            }
        }
    }
    return 0;
}

__attribute__((constructor)) static void audio_constructor(void) {
    audio_pthread_t net_thread;
    audio_pthread_t hook_thread;
    audio_pthread_t watch_thread;
    audio_open_log();
    log_event("DouyinAudio init");
    if (pthread_create(&net_thread, 0, audio_net_thread, 0) == 0) {
        (void)pthread_detach(net_thread);
    } else {
        log_event("udp thread start failed");
    }
    if (pthread_create(&watch_thread, 0, audio_watch_thread, 0) == 0) {
        (void)pthread_detach(watch_thread);
    } else {
        log_event("watch thread start failed");
    }
    if (pthread_create(&hook_thread, 0, audio_delayed_setup, 0) == 0) {
        (void)pthread_detach(hook_thread);
    } else {
        audio_setup();
    }
}

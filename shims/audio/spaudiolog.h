// Shared by the CoreAudio and AudioToolbox shims (#included into each generated shim, after its
// header). Passes calls through to the real visionOS library and logs them.
#include <dlfcn.h>
#include <objc/message.h>
#include <stdlib.h>

typedef int32_t SPStatus;

// Default hardware output sample rate on iPhone, iPad, and Vision Pro. Matching the hardware rate
// avoids continuous real-time software sample-rate conversion in RemoteIO and keeps callback frame
// counts aligned to power-of-two blocks instead of fractional 941-frame chunks.
#define SP_CLIENT_RATE_FALLBACK 48000.0

static __attribute__((unused)) double sp_audio_client_rate(void) {
    const char *env = getenv("SP_AUDIO_RATE");
    if (env && env[0]) {
        char *end = NULL;
        double v = strtod(env, &end);
        if (end != env && *end == '\0' && v >= 8000.0 && v <= 192000.0) return v;
    }
    Class cls = NSClassFromString(@"AVAudioSession");
    if (cls) {
        id session = ((id (*)(Class, SEL))objc_msgSend)(cls, sel_getUid("sharedInstance"));
        if (session) {
            double rate = ((double (*)(id, SEL))objc_msgSend)(session, sel_getUid("sampleRate"));
            if (rate >= 8000.0 && rate <= 192000.0) return rate;
        }
    }
    return SP_CLIENT_RATE_FALLBACK;
}

static __attribute__((unused)) uint32_t sp_audio_preferred_buffer_frames(void) {
    const char *env = getenv("SP_AUDIO_BUFFER_FRAMES");
    if (env && env[0]) {
        char *end = NULL;
        long v = strtol(env, &end, 10);
        if (end != env && *end == '\0' && v >= 256 && v <= 4096) return (uint32_t)v;
    }
    return 1024;
}

// The real function from the system framework, bypassing this shim's own export of the same name.
static void *sp_real(const char *framework, const char *sym) {
    void *h = dlopen(framework, RTLD_LAZY | RTLD_NOLOAD) ?: dlopen(framework, RTLD_LAZY);
    void *p = h ? dlsym(h, sym) : NULL;
    if (!p) {
        char buf[160];
        snprintf(buf, sizeof buf, "no real %s in %s", sym, framework);
        sp_stub_log(buf);
    }
    return p;
}

// 'abcd' as text; non-printable codes as hex.
static const char *sp_fourcc(uint32_t c, char out[12]) {
    char s[4] = {(char)(c >> 24), (char)(c >> 16), (char)(c >> 8), (char)c};
    for (int i = 0; i < 4; i++)
        if (s[i] < 32 || s[i] > 126) { snprintf(out, 12, "0x%x", c); return out; }
    snprintf(out, 12, "'%.4s'", s);
    return out;
}

// Log at most `limit` lines per call site. Fast-path with a relaxed load so exhausted sites never
// issue an atomic read-modify-write.
#define SP_LOGF(limit, ...) do { \
    static atomic_int n; \
    if (atomic_load_explicit(&n, memory_order_relaxed) < (limit) && \
        atomic_fetch_add_explicit(&n, 1, memory_order_relaxed) < (limit)) { \
        char buf[256]; \
        snprintf(buf, sizeof buf, __VA_ARGS__); \
        sp_stub_log(buf); \
    } \
} while (0)

// The first bytes of a property value, as u32s, for the log.
static const char *sp_hex(const void *p, uint32_t size, char out[64]) {
    out[0] = 0;
    if (!p) return out;
    size_t len = 0;
    for (uint32_t i = 0; i + 4 <= size && i < 24; i += 4)
        len += snprintf(out + len, 64 - len, "%s%x", i ? " " : "", ((const uint32_t *)p)[i / 4]);
    return out;
}

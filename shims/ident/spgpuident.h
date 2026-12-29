// SP_GPU_IDENT, an experiment, off by default: the client finds one made-up IOAccelerator that answers as an
// Apple silicon Mac's does. #included by spiokit.c, whose wrappers ask it first.
//
// On a Mac the client looks its GPU's maker up in the IOKit registry: IOServiceMatching("IOAccelerator"), and
// each match's properties. An app on iOS or visionOS gets an empty iterator (the sandbox), and the client's
// graphics log then names AMD as the maker of Apple's GPU. Whether it also draws in another way for it is
// what the experiment is for: docs/internals/shims.md.
//
// Only what's true of the device's GPU is answered: Apple's vendor id, its name, its core count where Apple
// publishes it, and Metal's own registry id, by which a match and an MTLDevice are told to be the same. The rest
// is "no such property", as an M4 says for the PCI ones (device-id, VRAM,totalMB, ...). What the GPU can do
// is still Metal's to answer.
//
// Only the client's imports come here (spguest binds them to the shims; Apple's frameworks call IOKit itself).
// The launcher decides for each start (apps/client/spgpuident.m) and says so in SP_GPU_IDENT_START, which
// nothing else sets. Without it each wrapper compares one int.
#pragma once
#include <objc/message.h>
#include <os/lock.h>
#include <stdbool.h>

// The entry, beside the made-up en0's names, and its iterators. An iterator keeps its own place, as two may be
// open at once: the client matches accelerators twice at its start.
enum { SP_GPU_ENTRY = 0x7ffffff4, SP_GPU_ITERS = 0x7ffffe00, SP_GPU_NITERS = 64 };
#define SP_GPU_ITER(o) ((o) >= SP_GPU_ITERS && (o) < SP_GPU_ITERS + SP_GPU_NITERS)
static _Atomic int sp_gpu_left[SP_GPU_NITERS];  // how many entries each has still to give

static bool sp_gpu_on(void) {
    static _Atomic int on = -1;  // read once, at the client's first question: the launcher set it before
    int v = atomic_load_explicit(&on, memory_order_relaxed);
    if (v < 0) {
        const char *s = getenv("SP_GPU_IDENT_START");
        v = s && !strcmp(s, "apple");
        atomic_store_explicit(&on, v, memory_order_relaxed);
    }
    return v;
}

static unsigned sp_gpu_iter(int entries) {
    static _Atomic unsigned next;
    unsigned i = atomic_fetch_add(&next, 1) % SP_GPU_NITERS;
    atomic_store(&sp_gpu_left[i], entries);
    return SP_GPU_ITERS + i;
}
static unsigned sp_gpu_next(unsigned it) {
    _Atomic int *left = &sp_gpu_left[it - SP_GPU_ITERS];
    int n = atomic_load(left);
    while (n > 0 && !atomic_compare_exchange_weak(left, &n, n - 1)) {}
    return n > 0 ? SP_GPU_ENTRY : 0;
}

// Whether a matching dictionary asks for IOAccelerator, and nothing more. By what's in it, not by its address, which a
// freed dictionary's successor can have.
static bool sp_gpu_wanted(CFDictionaryRef m) {
    if (!sp_gpu_on() || !m || CFGetTypeID(m) != CFDictionaryGetTypeID() || CFDictionaryGetCount(m) != 1) return false;
    CFTypeRef c = CFDictionaryGetValue(m, CFSTR("IOProviderClass"));
    return c && CFEqual(c, CFSTR("IOAccelerator"));
}

// Metal's device: the one every MTLCreateSystemDefaultDevice returns, so asking early makes no second one. Kept.
static void *sp_gpu_device(void) {
    static void *dev;
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&lock);
    if (!dev) {
        void *h = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY);
        void *(*make)(void) = h ? (void *(*)(void))dlsym(h, "MTLCreateSystemDefaultDevice") : NULL;
        if (make) dev = make();
    }
    os_unfair_lock_unlock(&lock);
    return dev;
}
static unsigned long long sp_gpu_registry_id(void) {
    void *d = sp_gpu_device();
    return d ? ((unsigned long long (*)(void *, SEL))objc_msgSend)(d, sel_registerName("registryID")) : 0;
}
static CFStringRef sp_gpu_name(void) {  // +0
    void *d = sp_gpu_device();
    return d ? ((CFStringRef (*)(void *, SEL))objc_msgSend)(d, sel_registerName("name")) : NULL;
}

// Cores by Metal's name for the GPU, from Apple's specifications. iOS has no public call for it, so a GPU that isn't here
// has none to tell, and one sold with more than one count can't be here.
static int sp_gpu_cores(CFStringRef name) {
    return name && CFEqual(name, CFSTR("Apple A20 Pro GPU")) ? 7 : 0;  // apple.com/iphone-duo/specs
}

// Every property there is to answer, with an M4's types.
static CFMutableDictionaryRef sp_gpu_properties(void) {  // +1
    CFMutableDictionaryRef d = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    static const uint8_t apple[4] = {0x6b, 0x10, 0, 0};  // 0x106b, little-endian in 4 bytes of data
    CFDataRef vendor = CFDataCreate(NULL, apple, sizeof apple);
    CFDictionarySetValue(d, CFSTR("vendor-id"), vendor);
    CFRelease(vendor);
    CFStringRef name = sp_gpu_name();
    if (name) CFDictionarySetValue(d, CFSTR("model"), name);
    int cores = sp_gpu_cores(name);
    if (cores) {
        CFNumberRef n = CFNumberCreate(NULL, kCFNumberIntType, &cores);
        CFDictionarySetValue(d, CFSTR("gpu-core-count"), n);
        CFRelease(n);
    }
    // Always there on a Mac, so code that looks into it may not expect none. Its figures the sandbox hides: empty.
    CFDictionaryRef stats = CFDictionaryCreate(NULL, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(d, CFSTR("PerformanceStatistics"), stats);
    CFRelease(stats);
    return d;
}

// Each name asked for, once, and whether it was answered.
static void sp_gpu_asked(CFStringRef key, CFTypeRef v) {
    static CFMutableSetRef told;
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&lock);
    if (!told) told = CFSetCreateMutable(NULL, 0, &kCFTypeSetCallBacks);
    bool first = !CFSetContainsValue(told, key) && CFSetGetCount(told) < 64;
    if (first) {  // a copy: the caller's may be a mutable string
        CFStringRef k = CFStringCreateCopy(NULL, key);
        CFSetAddValue(told, k);
        CFRelease(k);
    }
    os_unfair_lock_unlock(&lock);
    if (!first) return;
    char k[128], d[96], line[300];
    sp_cf_cstr(key, k, sizeof k);
    sp_cf_desc(v, d, sizeof d);
    snprintf(line, sizeof line, "gpu ident: asked \"%s\": %s%s", k, v ? "answered, " : "not answered", v ? d : "");
    sp_stub_log(line);
}
static CFTypeRef sp_gpu_property(CFStringRef key) {  // +1
    if (!key) return NULL;
    CFMutableDictionaryRef d = sp_gpu_properties();
    CFTypeRef v = CFDictionaryGetValue(d, key);
    if (v) CFRetain(v);
    CFRelease(d);
    sp_gpu_asked(key, v);
    return v;
}

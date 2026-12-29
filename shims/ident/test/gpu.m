// spiokit.c's made-up accelerator (spgpuident.h) on the Mac, beside the Mac's own: `gpu on` with
// SP_GPU_IDENT_START=apple, `gpu off` without. The companion's GpuIdentTests runs both. The calls below bind to the
// wrappers, which are in this program, as the client's bind to the shim; `real` is IOKit itself.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "../mac-prelude.h"
#include "../spiokit.c"
#include <dlfcn.h>

#define CHECK(ok, ...) do { if (!(ok)) { printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); puts(""); exit(1); } } while (0)
#define REAL(name) ((__typeof__(&sp_##name))dlsym(iokit, #name))
static const int not_found = 0xe00002c0;

static CFMutableDictionaryRef match(const char *c) { return sp_IOServiceMatching(c); }

int main(int argc, char **argv) {
    @autoreleasepool {
        bool on = argc > 1 && !strcmp(argv[1], "on");
        void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
        id<MTLDevice> metal = MTLCreateSystemDefaultDevice();
        CHECK(iokit && metal, "a Mac with Metal");
        CHECK(sp_gpu_on() == on, "on only when told");

        // The Mac's own accelerator, through IOKit itself.
        unsigned rit = 0, real = 0, more = 0;
        CHECK(!REAL(IOServiceGetMatchingServices)(0, REAL(IOServiceMatching)("IOAccelerator"), &rit), "the Mac's own");
        real = REAL(IOIteratorNext)(rit), more = REAL(IOIteratorNext)(rit);
        CHECK(real, "a Mac has an accelerator");

        unsigned it = 0, e = 0;
        CFMutableDictionaryRef m = match("IOAccelerator");
        CFRetain(m);
        CFIndex held = CFGetRetainCount(m);
        CHECK(!sp_IOServiceGetMatchingServices(0, m, &it) && it, "a match");
        CHECK(CFGetRetainCount(m) == held - 1, "the dictionary is consumed once");
        CFRelease(m);
        CHECK(sp_IOIteratorIsValid(it), "a valid iterator");
        e = sp_IOIteratorNext(it);
        unsigned long long id = 0, theirs = 0;
        CHECK(!sp_IORegistryEntryGetRegistryEntryID(e, &id), "its id");
        CHECK(!REAL(IORegistryEntryGetRegistryEntryID)(real, &theirs), "the Mac's id");
        CHECK(id == metal.registryID && (more || id == theirs), "Metal's id: %llx %llx %llx", id, (unsigned long long)metal.registryID, theirs);
        if (!on) {  // the Mac's own, untouched
            CHECK(e != SP_GPU_ENTRY && !SP_GPU_ITER(it) && !SP_FAKE(SP_GPU_ENTRY) && !SP_FAKE(SP_GPU_ITERS), "nothing made up");
            CHECK(sp_IOObjectIsEqualTo(e, real), "the Mac's accelerator");
            unsigned parents = 0, children = 0;
            CHECK(!sp_IORegistryEntryGetParentIterator(e, "IOService", &parents) && sp_IOIteratorNext(parents), "its parent, passed on");
            CHECK(!sp_IORegistryEntryGetChildIterator(e, "IOService", &children) && children, "its children, passed on");
            sp_IOObjectRelease(parents), sp_IOObjectRelease(children), sp_IOObjectRelease(e), sp_IOObjectRelease(it);
            puts("ok");
            return 0;
        }
        CHECK(e == SP_GPU_ENTRY && !sp_IOIteratorNext(it) && !sp_IOIteratorNext(it), "one, then none");

        // Two iterators open at once keep their own places, and a fresh one starts over.
        unsigned a = 0, b = 0;
        sp_IOServiceGetMatchingServices(0, match("IOAccelerator"), &a);
        sp_IOServiceGetMatchingServices(0, match("IOAccelerator"), &b);
        CHECK(a != b && sp_IOIteratorNext(a) == e && !sp_IOIteratorNext(a) && sp_IOIteratorNext(b) == e && !sp_IOIteratorNext(b), "two");
        for (int i = 0; i < 1000; i++) {  // more than there are names
            sp_IOServiceGetMatchingServices(0, match("IOAccelerator"), &a);
            CHECK(sp_IOIteratorNext(a) == e && !sp_IOIteratorNext(a) && !sp_IOObjectRelease(a), "round %d", i);
        }
        m = match("IOAccelerator");
        CFRetain(m);
        held = CFGetRetainCount(m);
        CHECK(sp_IOServiceGetMatchingService(0, m) == e && CFGetRetainCount(m) == held - 1, "the one-object call, which consumes it too");
        CFRelease(m);

        // What it answers, by each of the three calls, has the Mac's types, and its values where they're the GPU's own.
        for (NSString *k in @[@"vendor-id", @"model", @"device-id", @"subsystem-id", @"revision-id", @"VRAM,totalMB", @"VRAM,totalsize"]) {
            CFStringRef key = (__bridge CFStringRef)k;
            CFTypeRef want = REAL(IORegistryEntrySearchCFProperty)(real, "IOService", key, NULL, 3);
            CFTypeRef one = sp_IORegistryEntryCreateCFProperty(e, key, NULL, 0), found = sp_IORegistryEntrySearchCFProperty(e, "IOService", key, NULL, 3);
            CHECK(!want == !one && !want == !found, "%s: there or not, as on a Mac", k.UTF8String);
            CHECK(!want || (CFEqual(want, one) && CFEqual(want, found)), "%s: the Mac's value", k.UTF8String);
            if (want) CFRelease(want), CFRelease(one), CFRelease(found);
        }
        CFTypeRef stats = sp_IORegistryEntryCreateCFProperty(e, CFSTR("PerformanceStatistics"), NULL, 0);
        CHECK(stats && CFGetTypeID(stats) == CFDictionaryGetTypeID() && !CFDictionaryGetCount(stats), "statistics with nothing in them");
        CFRelease(stats);
        CFTypeRef cores = sp_IORegistryEntryCreateCFProperty(e, CFSTR("gpu-core-count"), NULL, 0);
        CHECK(!cores, "no made-up core count for a GPU that isn't listed");
        CHECK(sp_gpu_cores(CFSTR("Apple A20 Pro GPU")) == 7 && !sp_gpu_cores(CFSTR("Apple M4")) && !sp_gpu_cores(NULL), "the listed one's");
        CFMutableDictionaryRef all = NULL;
        CHECK(!sp_IORegistryEntryCreateCFProperties(e, &all, NULL, 0) && all, "all at once");
        CHECK(CFDictionaryGetCount(all) == 3 && CFDictionaryContainsKey(all, CFSTR("vendor-id")), "the same ones");
        CFRelease(all);

        // Its place in the registry, and its references.
        unsigned p = 7;
        CHECK(sp_IORegistryEntryGetParentEntry(e, "IOService", &p) == not_found, "no parent to show");
        CHECK(!sp_IORegistryEntryGetParentIterator(e, "IOService", &p) && sp_IOIteratorIsValid(p) && !sp_IOIteratorNext(p), "an empty iterator");
        CHECK(!sp_IORegistryEntryGetChildIterator(e, "IOService", &p) && sp_IOIteratorIsValid(p) && !sp_IOIteratorNext(p), "and another");
        CHECK(!sp_IOObjectRetain(e) && !sp_IOObjectRelease(e) && !sp_IOObjectRelease(e) && !sp_IOObjectRelease(p), "retain and release");
        CHECK(sp_IOObjectIsEqualTo(e, e) && !sp_IOObjectIsEqualTo(e, real) && !sp_IOObjectIsEqualTo(real, e), "equal to itself only");

        // Every other match is IOKit's, and so is a narrower one for an accelerator.
        unsigned other = 0;
        CHECK(!sp_IOServiceGetMatchingServices(0, match("IOPlatformExpertDevice"), &other) && !SP_GPU_ITER(other), "another class");
        unsigned o = sp_IOIteratorNext(other);
        CHECK(o && o != SP_GPU_ENTRY, "is found as ever");
        sp_IOObjectRelease(o), sp_IOObjectRelease(other);
        m = match("IOAccelerator");
        CFDictionarySetValue(m, CFSTR("IOMatchCategory"), CFSTR("IOAccelerator"));
        CHECK(!sp_IOServiceGetMatchingServices(0, m, &other) && !SP_GPU_ITER(other), "a match with more in it");
        sp_IOObjectRelease(other);
        // Apple's frameworks don't come through here: IOKit's own call still finds the Mac's.
        CHECK(REAL(IOServiceGetMatchingService)(0, REAL(IOServiceMatching)("IOAccelerator")) != SP_GPU_ENTRY, "IOKit's own call");
        REAL(IOObjectRelease)(real), REAL(IOObjectRelease)(rit);
    }
    puts("ok");
    return 0;
}

// What main.m here and research/colordraw's have in common: the three arms, the GPU's energy, and the medians.
#include <dlfcn.h>

enum { ARMS = 3 };
static const char *const arm_names[ARMS] = {"no hooks", "hooks, off", "hooks, on"};

// The chip's own count of the GPU's energy, J (IOReport: no public API, but it needs no root).
static CFMutableDictionaryRef channels;
static void *subscription;
static CFDictionaryRef (*take)(void *, CFMutableDictionaryRef, CFTypeRef), (*delta)(CFDictionaryRef, CFDictionaryRef, CFTypeRef);
static CFStringRef (*channel_name)(CFDictionaryRef), (*channel_unit)(CFDictionaryRef);
static int64_t (*channel_value)(CFDictionaryRef, int);
static BOOL energy_open(void) {
    void *h = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW);
    if (!h) return NO;
    CFDictionaryRef (*group)(CFStringRef, CFStringRef, uint64_t, uint64_t, uint64_t) = dlsym(h, "IOReportCopyChannelsInGroup");
    void *(*subscribe)(void *, CFMutableDictionaryRef, CFMutableDictionaryRef *, uint64_t, CFTypeRef) = dlsym(h, "IOReportCreateSubscription");
    take = dlsym(h, "IOReportCreateSamples"), delta = dlsym(h, "IOReportCreateSamplesDelta");
    channel_name = dlsym(h, "IOReportChannelGetChannelName"), channel_unit = dlsym(h, "IOReportChannelGetUnitLabel"), channel_value = dlsym(h, "IOReportSimpleGetIntegerValue");
    CFDictionaryRef c = group(CFSTR("Energy Model"), NULL, 0, 0, 0);
    if (!c) return NO;
    channels = CFDictionaryCreateMutableCopy(NULL, 0, c);
    CFMutableDictionaryRef got = NULL;
    subscription = subscribe(NULL, channels, &got, 0, NULL);
    return subscription != NULL;
}
static double joules(CFDictionaryRef a, CFDictionaryRef b) {
    NSDictionary *d = CFBridgingRelease(delta(a, b, NULL));
    double j = 0;
    for (id c in d[@"IOReportChannels"]) {
        if (![(__bridge id)channel_name((__bridge CFDictionaryRef)c) isEqual:@"GPU Energy"]) continue;
        NSString *u = [(__bridge NSString *)channel_unit((__bridge CFDictionaryRef)c) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        j += channel_value((__bridge CFDictionaryRef)c, 0) * ([u isEqual:@"nJ"] ? 1e-9 : [u isEqual:@"uJ"] ? 1e-6 : 1e-3);
    }
    return j;
}

static int by_value(const void *a, const void *b) { double x = *(double *)a, y = *(double *)b; return (x > y) - (x < y); }
static double at(double *v, int n, double p) {
    double s[256];
    memcpy(s, v, n * sizeof *s);
    qsort(s, n, sizeof *s, by_value);
    return s[(int)(p * (n - 1) + .5)];
}
static void report(const char *what, double v[ARMS][256], int n) {
    printf("  %s, median [quartiles], and the pairs' difference from no hooks\n", what);
    for (int a = 0; a < ARMS; a++) {
        double d[256];
        for (int i = 0; i < n; i++) d[i] = v[a][i] - v[0][i];
        printf("    %-11s %9.3f [%.3f %.3f]   %+.3f [%+.3f %+.3f]\n", arm_names[a], at(v[a], n, .5), at(v[a], n, .25), at(v[a], n, .75), at(d, n, .5), at(d, n, .25), at(d, n, .75));
    }
}

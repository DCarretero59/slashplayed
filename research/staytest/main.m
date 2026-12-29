// staytest: a toy game on the shims, for whether SP_STAY_CONNECTED keeps an app running in the background and what goes
// on in it there. README.md has the question and the results.
//
// It does what matters here the way the game does: a main loop of its own that shares the main thread with UIKit
// (spuikit.m) and waits for a thread that draws, so it would hang on one parked at the GPU gate (spgpu.m); a sound
// through the macOS output unit; and a TCP connection served by a thread that needs nothing of the main loop.
// server.py is the other end. Those three files and spstay.m are the AppKit shim's own, included here, since the
// Simulator's SDK lacks API that others of it use; the AudioToolbox and System shims are whole.
// Documents/staytest.txt: SP_STAY_CONNECTED's value, the server's address and port as it prints them, and "nosound"
// for a game that plays none (the Simulator never suspends an app whose audio session is active).
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#include <netdb.h>
#include <os/log.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <unistd.h>

@interface NSApplication : NSObject
@end
@implementation NSApplication
@end
@interface NSAlert : NSObject
@end
@implementation NSAlert
@end
static id sp_NSApp;
static void sp_stub_log(const char *what) { fprintf(stderr, "[sp:AppKit] %s\n", what); }
#include "../../shims/appkit/spuikit.m"
static void sp_stats_start(void) {}
static void sp_stats_say(const char *s) { fprintf(stderr, "[sp:AppKit] %s\n", s); }
static void sp_stats_record_commit(id<MTLCommandBuffer> cb) {}
static void sp_stats_drawable(uint64_t ns) {}
static void sp_loading_attach(void) {}
static void sp_window_scene_connected(void) {}
static void sp_scene_connect_late(void) {}
static UIViewController *sp_make_root_view_controller(void) { return [UIViewController new]; }
static void sp_thermal_flush_for_background(void) {}
static uint64_t sp_aside_lowest;
static uint64_t sp_aside_available(void) { return 0; }
static uint64_t sp_aside_footprint(void) {
    task_vm_info_data_t vm;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    return task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) ? 0 : vm.phys_footprint;
}
static void sp_aside_attach(id<MTLDevice> dev) {}
static BOOL sp_aside_bring_back(void) { return YES; }
static void sp_aside_leave(void) {}
static void sp_aside_forget(void) {}
#include "../../shims/appkit/spgpu.m"
#include "../../shims/appkit/spstay.m"

// AudioToolbox's C calls, which the AudioToolbox shim defines.
typedef struct { uint32_t type, subType, manufacturer, flags, mask; } Description;
typedef struct { int32_t (*proc)(void *, uint32_t *, const void *, uint32_t, uint32_t, void *); void *ref; } Callback;
void *AudioComponentFindNext(void *after, const Description *what);
int32_t AudioComponentInstanceNew(void *component, void **unit);
int32_t AudioUnitSetProperty(void *unit, uint32_t property, uint32_t scope, uint32_t element, const void *data, uint32_t size);
int32_t AudioUnitInitialize(void *unit);
int32_t AudioOutputUnitStart(void *unit);
int32_t AudioOutputUnitStop(void *unit);

static atomic_long frames, turns, sounds;

static int32_t sound(void *ref, uint32_t *flags, const void *ts, uint32_t bus, uint32_t n, void *buffers) {
    struct { uint32_t n, pad; struct { uint32_t channels, bytes; float *data; } at[]; } *list = buffers;
    static float phase;
    for (uint32_t b = 0; b < list->n; b++)
        for (uint32_t i = 0; i < list->at[b].bytes / sizeof(float); i++) list->at[b].data[i] = 0.001f * sinf(phase += 0.03f);
    sounds++;
    return 0;
}

static void *play(void) {
    Description hal = {'auou', 'ahal', 'appl'};
    void *unit = NULL;
    AudioComponentInstanceNew(AudioComponentFindNext(NULL, &hal), &unit);
    Callback callback = {sound};
    AudioUnitSetProperty(unit, 23, 1, 0, &callback, sizeof callback);
    AudioUnitInitialize(unit);
    printf("staytest: sound = %d\n", AudioOutputUnitStart(unit));
    return unit;
}

// Answers the server, and says how the rest is doing each time: two lines a second while the app runs. As a game's
// network thread, it closes the connection at once when the server does.
static void *network(void *settings) {
    NSArray<NSString *> *where = (__bridge_transfer NSArray *)settings;
    struct addrinfo *to, hints = {.ai_flags = AI_NUMERICHOST, .ai_socktype = SOCK_STREAM};
    if (getaddrinfo(where[1].UTF8String, where[2].UTF8String, &hints, &to)) return fprintf(stderr, "staytest: no address\n"), NULL;
    int fd = socket(to->ai_family, SOCK_STREAM, 0);
    if (connect(fd, to->ai_addr, to->ai_addrlen)) return perror("staytest: connect"), NULL;
    char line[256];
    for (ssize_t n; (n = recv(fd, line, sizeof line, 0)) > 0;) {
        send(fd, line, (size_t)n, 0);
        fprintf(stderr, "staytest: answered; %ld frames, %ld loop turns, %ld sound callbacks\n", (long)frames, (long)turns, (long)sounds);
    }
    fprintf(stderr, "staytest: the server is gone\n");
    close(fd);
    return NULL;
}

// As a game that restarts its sound when it likes, also while nobody is looking.
static void *restart_sound(void *unit) {
    for (;;) {
        sleep(7);
        AudioOutputUnitStop(unit);
        AudioOutputUnitStart(unit);
    }
}

static CAMetalLayer *layer;
static id<MTLCommandQueue> queue;
static dispatch_semaphore_t draw, drawn;
static void *render(void *unused) {
    for (;;) @autoreleasepool {
        dispatch_semaphore_wait(draw, DISPATCH_TIME_FOREVER);
        id<CAMetalDrawable> drawable = [layer nextDrawable];
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = drawable.texture;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0.1, 0.2 + 0.2 * sin(frames / 60.0), 0.3, 1);
        if (drawable) {
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            [[cb renderCommandEncoderWithDescriptor:pass] endEncoding];
            [cb presentDrawable:drawable];
            [cb commit];
            frames++;
        }
        dispatch_semaphore_signal(drawn);
    }
    return NULL;
}

int main(int argc, char **argv) {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/staytest.txt"];
    NSArray *settings = [[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL]
        componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    setenv("SP_STAY_CONNECTED", settings.count ? [settings[0] UTF8String] : "0", 1);
    sp_uikit_early(20);
    layer = [CAMetalLayer layer];
    layer.device = MTLCreateSystemDefaultDevice();
    layer.frame = sp_window.bounds;
    queue = [layer.device newCommandQueue];
    [sp_window.rootViewController.view.layer addSublayer:layer];
    sp_gpu_hook_layer(layer);
    pthread_t t;
    if (settings.count > 2) pthread_create(&t, NULL, network, (__bridge_retained void *)settings);
    if (![settings containsObject:@"nosound"]) pthread_create(&t, NULL, restart_sound, play());
    draw = dispatch_semaphore_create(0), drawn = dispatch_semaphore_create(0);
    pthread_create(&t, NULL, render, NULL);
    for (;; turns++) @autoreleasepool {
        sp_uikit_pump(NO);
        dispatch_semaphore_signal(draw);
        dispatch_semaphore_wait(drawn, DISPATCH_TIME_FOREVER);
    }
}

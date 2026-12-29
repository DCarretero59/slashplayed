// AudioToolbox shim (#included into the generated libspAudioToolbox): the client's AudioComponent and
// AudioUnit calls, passed through to visionOS's AudioToolbox and logged. The client asks for the
// macOS HAL output unit ('ahal'); it gets RemoteIO, made to look like AUHAL:
// - CurrentDevice is accepted and ignored (RemoteIO plays to the system's route).
// - Its stream format reads as the device's native hardware rate (typically 48 kHz interleaved
//   float), not RemoteIO's pre-initialization rate 0. The client mixes at the rate it reads there;
//   with 0 its mixer spun for ~20 ms of CPU per 10 ms callback, and with a mismatched 44.1 kHz rate
//   RemoteIO ran continuous software sample-rate conversion with unaligned 941-frame callbacks.
// - A playback audio session is set up before the unit is created, paused on background entry, and
//   resumed after interruptions or foreground return.
// - The microphone is never opened (see "no microphone" below).
#include "spaudiolog.h"
#include <objc/message.h>
#include <math.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <dlfcn.h>

// libspSystem's dladdr, which also names the frames of a client dyld didn't load (sp_set_client); the
// plain one without it.
static int sp_frame_dladdr(const void *pc, Dl_info *info) {
    static int (*f)(const void *, Dl_info *);
    if (!f) f = (int (*)(const void *, Dl_info *))dlsym(RTLD_DEFAULT, "sp_dladdr") ?: dladdr;
    return f(pc, info);
}

static void sp_audio_resume(const char *why);
static void sp_audio_pause(const char *why);

// Whether the app is in the background. The iPhone and iPad app may play audio there (UIBackgroundModes, for
// sp_audio_silence below), so a unit of the client's that started or went on there would be heard over whatever
// the player left for, and keep the game from being suspended. None does: a start waits for the way back.
static atomic_bool sp_audio_away;
#if !TARGET_OS_VISION && !TARGET_OS_OSX
__attribute__((constructor)) static void sp_audio_watch_app(void) {
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:@"UIApplicationDidEnterBackgroundNotification" object:nil queue:nil
                usingBlock:^(NSNotification *note) { sp_audio_away = true; }];
    [nc addObserverForName:@"UIApplicationDidBecomeActiveNotification" object:nil queue:nil
                usingBlock:^(NSNotification *note) { sp_audio_away = false; }];
}
#endif

// ---- no microphone. Voice chat can't work on the device: on the Mac the client runs it in a separate
// helper app it launches, and the device can't launch one. So the app has no
// NSMicrophoneUsageDescription, and without it TCC kills the process (__abort_with_payload) the moment
// anything asks for audio input: no prompt, no error. Every way the client could get there is closed:
// - AVCaptureDevice (AVFoundation, which the client links directly, unshimmed): the client imports
//   authorizationStatusForMediaType: and requestAccessForMediaType:completionHandler: with
//   AVMediaTypeAudio and AVMediaTypeVideo. sp_audio_no_microphone makes both answer "denied" (there's
//   no camera description either), so the system never asks TCC: the answer a Mac user who said no gets.
// - Input on an output unit (EnableIO on the input scope) or the voice-processing unit ('vpio', input
//   always on) is refused below with an error.
// - The HAL calls (spcoreaudio.m) answer from a fake device and touch no hardware, input or not.
// The audio session stays Playback, which has no input route.
enum { SP_AUTH_DENIED = 2 /* AVAuthorizationStatusDenied */ };

static bool sp_is_av_capture_type(id type) {
    // AVMediaTypeAudio and AVMediaTypeVideo are these strings, compared by value as AVFoundation does.
    return [type isKindOfClass:NSString.class] && ([type isEqual:@"soun"] || [type isEqual:@"vide"]);
}

// The launcher calls sp_audio_no_microphone once the client has loaded, before its entry point. Not an
// initializer: this shim doesn't link AVFoundation, so its initializer can run before AVFoundation's;
// AVFoundation then installs its own AVCaptureDevice methods over these (seen on macOS), and messaging
// the class that early crashes. By the time dlopen returns, every image the client links is initialized.
static void sp_refuse_capture(void) {
    Class cls = objc_getClass("AVCaptureDevice");  // the client links AVFoundation, so it's loaded
    if (!cls) {
        sp_stub_log("audio: no AVCaptureDevice, so no capture permission to refuse");
        return;
    }
    ((id (*)(id, SEL))objc_msgSend)(cls, sel_getUid("class"));  // +initialize first, if it swaps methods
    Method status = class_getClassMethod(cls, sel_getUid("authorizationStatusForMediaType:"));
    Method request = class_getClassMethod(cls, sel_getUid("requestAccessForMediaType:completionHandler:"));
    static long (*status_orig)(id, SEL, id);
    static void (*request_orig)(id, SEL, id, void (^)(BOOL));
    if (status) {
        status_orig = (long (*)(id, SEL, id))method_setImplementation(status, imp_implementationWithBlock(
            ^long(id self_, id type) {
                if (!sp_is_av_capture_type(type))
                    return status_orig(self_, sel_getUid("authorizationStatusForMediaType:"), type);
                SP_LOGF(10, "audio: +[AVCaptureDevice authorizationStatusForMediaType:%s] = denied (no capture)",
                        [type UTF8String]);
                return SP_AUTH_DENIED;
            }));
    }
    if (request) {
        request_orig = (void (*)(id, SEL, id, void (^)(BOOL)))method_setImplementation(request,
            imp_implementationWithBlock(^(id self_, id type, void (^done)(BOOL)) {
                if (!sp_is_av_capture_type(type)) {
                    request_orig(self_, sel_getUid("requestAccessForMediaType:completionHandler:"), type, done);
                    return;
                }
                SP_LOGF(10, "audio: +[AVCaptureDevice requestAccessForMediaType:%s] = NO (no capture)",
                        [type UTF8String]);
                // The real call answers later, on a queue of its own; a caller may rely on not being
                // called back inside its own call.
                if (done) dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ done(NO); });
            }));
    }
    sp_stub_log(status && request ? "audio: capture permission refused (no microphone)"
                                  : "audio: AVCaptureDevice permission methods missing; not all refused");
}

__attribute__((visibility("default"))) void sp_audio_no_microphone(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sp_refuse_capture(); });
}

// Sets up the app's audio session, once.
static void sp_audio_session(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = NSClassFromString(@"AVAudioSession");  // AVFAudio, loaded with the client's AVFoundation
        id session = ((id (*)(Class, SEL))objc_msgSend)(cls, sel_getUid("sharedInstance"));
        NSError *err = nil;
        // Playback, mixing with other apps' audio (option 1, MixWithOthers).
        BOOL ok = ((BOOL (*)(id, SEL, NSString *, NSUInteger, NSError **))objc_msgSend)(
            session, sel_getUid("setCategory:withOptions:error:"), @"AVAudioSessionCategoryPlayback", 1, &err);
        SP_LOGF(5, "AVAudioSession setCategory Playback: %d %s", ok, err.description.UTF8String ?: "");
        double target_rate = sp_audio_client_rate();
        uint32_t target_frames = sp_audio_preferred_buffer_frames();
        double req_dur = (double)target_frames / target_rate;
        err = nil;
        BOOL rate_ok = ((BOOL (*)(id, SEL, double, NSError **))objc_msgSend)(
            session, sel_getUid("setPreferredSampleRate:error:"), target_rate, &err);
        if (!rate_ok || err)
            SP_LOGF(5, "AVAudioSession setPreferredSampleRate(%.0f): %d %s", target_rate, rate_ok, err.description.UTF8String ?: "");
        err = nil;
        BOOL dur_ok = ((BOOL (*)(id, SEL, double, NSError **))objc_msgSend)(
            session, sel_getUid("setPreferredIOBufferDuration:error:"), req_dur, &err);
        if (!dur_ok || err)
            SP_LOGF(5, "AVAudioSession setPreferredIOBufferDuration(%.4f): %d %s", req_dur, dur_ok, err.description.UTF8String ?: "");
        err = nil;
        ok = ((BOOL (*)(id, SEL, BOOL, NSError **))objc_msgSend)(session, sel_getUid("setActive:error:"), YES, &err);
        SP_LOGF(5, "AVAudioSession setActive: %d %s", ok, err.description.UTF8String ?: "");
        double rate = ((double (*)(id, SEL))objc_msgSend)(session, sel_getUid("sampleRate"));
        double buffer = ((double (*)(id, SEL))objc_msgSend)(session, sel_getUid("IOBufferDuration"));
        // If iOS negotiated a shorter buffer than requested (e.g. 0.0100 s instead of 1024 / 48000 = 0.0213 s),
        // retry once against the active hardware sample rate after activation.
        if (rate > 0) {
            double desired = (double)target_frames / rate;
            if (fabs(buffer - desired) > 0.002) {
                err = nil;
                BOOL retry_ok = ((BOOL (*)(id, SEL, double, NSError **))objc_msgSend)(
                    session, sel_getUid("setPreferredIOBufferDuration:error:"), desired, &err);
                buffer = ((double (*)(id, SEL))objc_msgSend)(session, sel_getUid("IOBufferDuration"));
                SP_LOGF(5, "AVAudioSession retry IOBufferDuration(%.4f -> %.4f): %d %s",
                        desired, buffer, retry_ok, err.description.UTF8String ?: "");
            }
        }
        long channels = ((long (*)(id, SEL))objc_msgSend)(session, sel_getUid("outputNumberOfChannels"));
        SP_LOGF(5, "AVAudioSession: %.0f Hz, IO buffer %.4f s (req %.4f s / %u frames), %ld output channels",
                rate, buffer, req_dur, target_frames, channels);
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserverForName:@"AVAudioSessionInterruptionNotification" object:nil queue:nil
                    usingBlock:^(NSNotification *note) {
            long type = [note.userInfo[@"AVAudioSessionInterruptionTypeKey"] longValue];  // 1 began, 0 ended
            sp_stub_log(type ? "audio: session interrupted" : "audio: session interruption ended");
            if (!type) sp_audio_resume("interruption ended");
        }];
        [nc addObserverForName:@"AVAudioSessionMediaServicesWereResetNotification" object:nil queue:nil
                    usingBlock:^(NSNotification *note) { sp_stub_log("audio: media services were reset"); }];
        // Stop started RemoteIO units while backgrounded so audio mixing does not burn CPU during
        // background grace tasks; UIApplicationDidBecomeActiveNotification resumes them on return.
        [nc addObserverForName:@"UIApplicationDidEnterBackgroundNotification" object:nil queue:nil
                    usingBlock:^(NSNotification *note) { sp_audio_pause("app entered background"); }];
        // An interruption doesn't always report its end; becoming active again is the other cue.
        [nc addObserverForName:@"UIApplicationDidBecomeActiveNotification" object:nil queue:nil
                    usingBlock:^(NSNotification *note) {
            sp_audio_away = false;  // whichever observer comes first
            sp_audio_resume("app became active");
        }];
    });
}

#define SP_AT "/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox"
#define SP_REAL(type, name) static type real; if (!real) real = (type)sp_real(SP_AT, #name)

typedef struct { uint32_t type, subType, manufacturer, flags, flagsMask; } SPComponentDesc;
typedef SPStatus (*SPRenderProc)(void *, uint32_t *, const void *, uint32_t, uint32_t, void *);
typedef struct { SPRenderProc proc; void *refCon; } SPRenderCallback;

typedef void *(*SPFindNext)(void *, const SPComponentDesc *);
typedef SPStatus (*SPInstNew)(void *, void **);
typedef SPStatus (*SPUnitFn)(void *);
typedef SPStatus (*SPUnitGet)(void *, uint32_t, uint32_t, uint32_t, void *, uint32_t *);
typedef SPStatus (*SPUnitSet)(void *, uint32_t, uint32_t, uint32_t, const void *, uint32_t);
typedef SPStatus (*SPUnitRender)(void *, uint32_t *, const void *, uint32_t, uint32_t, void *);

// Units made from a component found as RemoteIO in place of a macOS output unit.
static void *sp_rio_component;
enum { SP_MAX_RIO_UNITS = 8 };
static void *_Atomic sp_rio_units[SP_MAX_RIO_UNITS];
static atomic_bool sp_rio_started[SP_MAX_RIO_UNITS];  // the client started it and hasn't stopped it
static atomic_uint sp_rio_device = 0;  // what the client last set as CurrentDevice

static bool sp_is_rio_unit(void *unit) {
    for (int i = 0; i < SP_MAX_RIO_UNITS; i++)
        if (unit && sp_rio_units[i] == unit) return true;
    return false;
}

void *sp_AudioComponentFindNext(void *after, const SPComponentDesc *d) __asm__("_AudioComponentFindNext");
void *sp_AudioComponentFindNext(void *after, const SPComponentDesc *d) {
    SP_REAL(SPFindNext, AudioComponentFindNext);
    // The voice-processing unit records as soon as it starts (see "no microphone"): not found.
    bool vpio = d && d->type == 'auou' && d->subType == 'vpio';
    void *c = real && !vpio ? real(after, d) : NULL;
    const char *how = vpio ? " (refused: no microphone)" : "";
    // macOS's output units (HAL, default, system) don't exist on visionOS; RemoteIO is the equivalent.
    if (!c && real && d && d->type == 'auou' &&
        (d->subType == 'ahal' || d->subType == 'def ' || d->subType == 'sys ')) {
        SPComponentDesc rio = *d;
        rio.subType = 'rioc';
        c = real(after, &rio);
        if (c) sp_rio_component = c;
        how = " (as 'rioc')";
    }
    char a[12], b[12], m[12];
    SP_LOGF(50, "AudioComponentFindNext(%p, %s %s %s) = %p%s", after, d ? sp_fourcc(d->type, a) : "-",
            d ? sp_fourcc(d->subType, b) : "-", d ? sp_fourcc(d->manufacturer, m) : "-", c, how);
    return c;
}

SPStatus sp_AudioComponentInstanceNew(void *comp, void **out) __asm__("_AudioComponentInstanceNew");
SPStatus sp_AudioComponentInstanceNew(void *comp, void **out) {
    SP_REAL(SPInstNew, AudioComponentInstanceNew);
    // Activate and configure AVAudioSession BEFORE instantiating RemoteIO so the unit initializes
    // with the negotiated hardware sample rate and IO buffer duration from the start.
    if (comp && comp == sp_rio_component) sp_audio_session();
    SPStatus st = real ? real(comp, out) : -1;
    if (st == 0 && out && comp && comp == sp_rio_component) {
        for (int i = 0; i < SP_MAX_RIO_UNITS; i++) {
            void *expected = NULL;
            if (atomic_compare_exchange_strong(&sp_rio_units[i], &expected, *out)) break;
        }
    }
    SP_LOGF(50, "AudioComponentInstanceNew(%p) = %d, unit %p", comp, st, out ? *out : NULL);
    return st;
}

#define SP_UNIT_FN(name, limit) \
SPStatus sp_##name(void *unit) __asm__("_" #name); \
SPStatus sp_##name(void *unit) { \
    SP_REAL(SPUnitFn, name); \
    SPStatus st = real ? real(unit) : -1; \
    SP_LOGF(limit, #name "(%p) = %d", unit, st); \
    return st; \
}
SP_UNIT_FN(AudioUnitInitialize, 50)
SP_UNIT_FN(AudioUnitUninitialize, 50)

static void sp_rio_set_started(void *unit, bool started) {
    for (int i = 0; unit && i < SP_MAX_RIO_UNITS; i++)
        if (sp_rio_units[i] == unit) sp_rio_started[i] = started;
}

SPStatus sp_AudioOutputUnitStart(void *unit) __asm__("_AudioOutputUnitStart");
SPStatus sp_AudioOutputUnitStart(void *unit) {
    SP_REAL(SPUnitFn, AudioOutputUnitStart);
    if (sp_audio_away && sp_is_rio_unit(unit)) {
        sp_rio_set_started(unit, true);
        SP_LOGF(50, "AudioOutputUnitStart(%p): in the background, so on the way back", unit);
        return 0;
    }
    SPStatus st = real ? real(unit) : -1;
    if (st == 0) sp_rio_set_started(unit, true);
    // The app left meanwhile, and sp_audio_pause may have looked before this one counted as started.
    if (st == 0 && sp_audio_away) sp_audio_pause("started while leaving");
    SP_LOGF(50, "AudioOutputUnitStart(%p) = %d", unit, st);
    return st;
}

SPStatus sp_AudioOutputUnitStop(void *unit) __asm__("_AudioOutputUnitStop");
SPStatus sp_AudioOutputUnitStop(void *unit) {
    SP_REAL(SPUnitFn, AudioOutputUnitStop);
    SPStatus st = real ? real(unit) : -1;
    sp_rio_set_started(unit, false);
    SP_LOGF(50, "AudioOutputUnitStop(%p) = %d", unit, st);
    return st;
}

// Stops started RemoteIO units while backgrounded without clearing sp_rio_started so
// sp_audio_resume restarts them on foreground return.
static void sp_audio_pause(const char *why) {
    SP_REAL(SPUnitFn, AudioOutputUnitStop);
    int stopped = 0;
    for (int i = 0; i < SP_MAX_RIO_UNITS; i++) {
        void *unit = atomic_load_explicit(&sp_rio_units[i], memory_order_acquire);
        if (unit && atomic_load_explicit(&sp_rio_started[i], memory_order_acquire) && real) {
            real(unit);
            stopped++;
        }
    }
    if (stopped) {
        char buf[128];
        snprintf(buf, sizeof buf, "audio: paused %d unit%s (%s)", stopped, stopped == 1 ? "" : "s", why);
        sp_stub_log(buf);
    }
}

// Reactivates the session and starts again the units the client had running (starting a running
// unit does nothing).
static void sp_audio_resume(const char *why) {
    if (sp_audio_away) return;  // an interruption that ended in the background: becoming active resumes
    SP_REAL(SPUnitFn, AudioOutputUnitStart);
    id session = ((id (*)(Class, SEL))objc_msgSend)(NSClassFromString(@"AVAudioSession"), sel_getUid("sharedInstance"));
    NSError *err = nil;
    BOOL ok = ((BOOL (*)(id, SEL, BOOL, NSError **))objc_msgSend)(session, sel_getUid("setActive:error:"), YES, &err);
    NSMutableString *msg = [NSMutableString stringWithFormat:@"audio: resume (%s): setActive %d%s%@", why, ok,
                            err ? " " : "", err ? err.localizedDescription : @""];
    for (int i = 0; i < SP_MAX_RIO_UNITS; i++) {
        void *unit = atomic_load_explicit(&sp_rio_units[i], memory_order_acquire);
        if (unit && atomic_load_explicit(&sp_rio_started[i], memory_order_acquire) && real)
            [msg appendFormat:@", start %p = %d", unit, real(unit)];
    }
    sp_stub_log(msg.UTF8String);
}

#if !TARGET_OS_VISION && !TARGET_OS_OSX
// ---- silence, for spstay.m in the AppKit shim: iOS keeps an app running in the background while it plays, also
// when what it plays is zeros. A unit of its own, made and disposed of each time, so that nothing of the client's
// runs and one that died with the media services isn't used again. The session is the game's: it mixes, so this
// never stops, ducks, or interrupts another app.
static SPStatus sp_silence_render(void *ref, uint32_t *flags, const void *ts, uint32_t bus, uint32_t frames, void *buffers) {
    struct { uint32_t n, pad; struct { uint32_t channels, bytes; void *data; } at[]; } *list = buffers;
    for (uint32_t i = 0; i < list->n; i++)
        if (list->at[i].data) memset(list->at[i].data, 0, list->at[i].bytes);
    return 0;
}

static void *sp_silence_unit;  // main thread only

static void sp_silence_stop(void) {
    SPUnitFn stop = (SPUnitFn)sp_real(SP_AT, "AudioOutputUnitStop");
    SPUnitFn dispose = (SPUnitFn)sp_real(SP_AT, "AudioComponentInstanceDispose");
    if (stop) stop(sp_silence_unit);
    if (dispose) dispose(sp_silence_unit);
    sp_silence_unit = NULL;
}

static SPStatus sp_silence_start(void) {
    SPFindNext find = (SPFindNext)sp_real(SP_AT, "AudioComponentFindNext");
    SPInstNew make = (SPInstNew)sp_real(SP_AT, "AudioComponentInstanceNew");
    SPUnitSet set = (SPUnitSet)sp_real(SP_AT, "AudioUnitSetProperty");
    SPUnitFn init = (SPUnitFn)sp_real(SP_AT, "AudioUnitInitialize"), start = (SPUnitFn)sp_real(SP_AT, "AudioOutputUnitStart");
    SPComponentDesc rio = {'auou', 'rioc', 'appl', 0, 0};
    void *component = find && make && set && init && start ? find(NULL, &rio) : NULL;
    if (!component) return -1;
    sp_audio_session();
    id session = ((id (*)(Class, SEL))objc_msgSend)(NSClassFromString(@"AVAudioSession"), sel_getUid("sharedInstance"));
    ((BOOL (*)(id, SEL, BOOL, NSError **))objc_msgSend)(session, sel_getUid("setActive:error:"), YES, NULL);
    SPStatus st = make(component, &sp_silence_unit);
    if (st) return st;
    uint32_t most = 4096;  // iOS asks for that much at once with the screen locked, and a unit that takes less fails
    SPRenderCallback render = {sp_silence_render, NULL};
    st = set(sp_silence_unit, 14 /* kAudioUnitProperty_MaximumFramesPerSlice */, 0, 0, &most, sizeof most);
    if (!st) st = set(sp_silence_unit, 23 /* kAudioUnitProperty_SetRenderCallback */, 1 /* input */, 0, &render, sizeof render);
    if (!st) st = init(sp_silence_unit);
    return st ?: start(sp_silence_unit);
}

// Main thread. YES when it plays, or, turned off, no longer does. It has to begin before the app is in the
// background, where iOS may refuse to start any. Off leaves the session as it is without this in the background:
// active, with nothing playing.
__attribute__((visibility("default"))) BOOL sp_audio_silence(BOOL on) {
    if (on == (sp_silence_unit != NULL)) return YES;
    SPStatus st = on ? sp_silence_start() : 0;
    if (on && !st) return YES;
    if (on) SP_LOGF(10, "audio: the silence didn't start (%d)", st);
    if (sp_silence_unit) sp_silence_stop();
    return !on;
}
#endif

SPStatus sp_AudioComponentInstanceDispose(void *unit) __asm__("_AudioComponentInstanceDispose");
SPStatus sp_AudioComponentInstanceDispose(void *unit) {
    SP_REAL(SPUnitFn, AudioComponentInstanceDispose);
    for (int i = 0; unit && i < SP_MAX_RIO_UNITS; i++) {
        void *expected = unit;
        if (atomic_compare_exchange_strong(&sp_rio_units[i], &expected, NULL)) sp_rio_started[i] = false;
    }
    SPStatus st = real ? real(unit) : -1;
    SP_LOGF(50, "AudioComponentInstanceDispose(%p) = %d", unit, st);
    return st;
}

SPStatus sp_AudioUnitGetProperty(void *unit, uint32_t prop, uint32_t scope, uint32_t elem, void *out, uint32_t *size) __asm__("_AudioUnitGetProperty");
SPStatus sp_AudioUnitGetProperty(void *unit, uint32_t prop, uint32_t scope, uint32_t elem, void *out, uint32_t *size) {
    SP_REAL(SPUnitGet, AudioUnitGetProperty);
    SPStatus st;
    const char *how = "";
    if (prop == 2000 /* kAudioOutputUnitProperty_CurrentDevice */ && sp_is_rio_unit(unit) && out && size &&
        *size >= 4) {
        *(uint32_t *)out = sp_rio_device;
        *size = 4;
        st = 0;
        how = " (RemoteIO: last set)";
    } else if (prop == 8 /* kAudioUnitProperty_StreamFormat */ && sp_is_rio_unit(unit) && out && size && *size >= 40) {
        // RemoteIO reports rate 0 and non-interleaved float before initialization; AUHAL reports the
        // device's format, and the client mixes at that rate (see the top of the file).
        st = real ? real(unit, prop, scope, elem, out, size) : -1;
        if (st == 0 && *(double *)out == 0) {
            sp_audio_session();
            double rate = sp_audio_client_rate();
            uint32_t asbd[10] = {0, 0, 'lpcm', 1 | 8 /* float, packed */, 8, 1, 8, 2, 32, 0};
            memcpy(asbd, &rate, sizeof rate);
            memcpy(out, asbd, sizeof asbd);
            *size = sizeof asbd;
            how = " (RemoteIO: AUHAL-style format)";
        }
    } else {
        st = real ? real(unit, prop, scope, elem, out, size) : -1;
    }
    char hex[64];
    SP_LOGF(200, "AudioUnitGetProperty(%p, prop %u, scope %u, elem %u) = %d%s, size %u: %s", unit, prop, scope,
            elem, st, how, size ? *size : 0, st ? "" : sp_hex(out, size ? *size : 0, hex));
    return st;
}

// ---- opt-in audio callback diagnostics (SP_AUDIO_DIAG=1). In production, the client's render
// callback is passed directly to RemoteIO with zero wrapper, zero thread-CPU syscalls, zero sample
// peak-scan, and zero polling watcher thread. When SP_AUDIO_DIAG=1 is set for bring-up or glitch
// triage, a detached Utility-QoS watcher logs the audio thread's stack if a callback runs past 12 ms.

static bool sp_audio_diag_enabled(void) {
    const char *v = getenv("SP_AUDIO_DIAG");
    return v && v[0] && strcmp(v, "0") != 0;
}

static _Atomic thread_act_t sp_audio_thread;
static _Atomic uint64_t sp_callback_entered;  // mach time, 0 when not in a callback
static mach_timebase_info_data_t sp_audio_tb;

// Poll closely during startup and for 10 seconds after a slow callback.
enum { SP_SLOW_CALLBACK_MS = 12, SP_WATCH_CLOSELY_S = 10, SP_WATCH_US = 2000, SP_WATCH_IDLE_US = 100000 };

static _Atomic uint64_t sp_callback_slow;

static void sp_log_audio_stack(double ms) {
    thread_act_t thread = atomic_load_explicit(&sp_audio_thread, memory_order_acquire);
    if (!thread) return;
    arm_thread_state64_t st;
    mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
    uintptr_t pcs[48];
    int n = 0;
    if (thread_suspend(thread) != KERN_SUCCESS) return;
    if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&st, &count) == KERN_SUCCESS) {
        pcs[n++] = (uintptr_t)arm_thread_state64_get_pc(st);
        pcs[n++] = (uintptr_t)arm_thread_state64_get_lr(st);
        uintptr_t *fp = (uintptr_t *)arm_thread_state64_get_fp(st);
        while (fp && n < 48 && !((uintptr_t)fp & 7)) {
            vm_size_t got;
            uintptr_t frame[2];
            if (vm_read_overwrite(mach_task_self(), (vm_address_t)fp, sizeof frame, (vm_address_t)frame, &got))
                break;
            if (!frame[1]) break;
            pcs[n++] = frame[1];
            if (frame[0] <= (uintptr_t)fp) break;
            fp = (uintptr_t *)frame[0];
        }
    }
    thread_resume(thread);
    @autoreleasepool {
        NSMutableString *msg = [NSMutableString stringWithFormat:@"render callback running %.1f ms:", ms];
        for (int i = 0; i < n; i++) {
            Dl_info info;
            if (sp_frame_dladdr((void *)pcs[i], &info) && info.dli_fname)
                [msg appendFormat:@"\n    %2d %s+0x%lx (%s)", i, strrchr(info.dli_fname, '/') + 1,
                                  pcs[i] - (uintptr_t)info.dli_fbase, info.dli_sname ?: "?"];
            else
                [msg appendFormat:@"\n    %2d 0x%lx", i, pcs[i]];
        }
        sp_stub_log(msg.UTF8String);
    }
}

static void *sp_callback_watch(void *arg) {
    (void)arg;
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    uint64_t sampled = 0;
    for (int samples = 0; samples < 6;) {
        uint64_t slow = sp_callback_slow;  // read before the clock, so the difference can't be negative
        double since = (mach_absolute_time() - slow) * sp_audio_tb.numer / sp_audio_tb.denom / 1e9;
        usleep(since < SP_WATCH_CLOSELY_S ? SP_WATCH_US : SP_WATCH_IDLE_US);
        uint64_t entered = sp_callback_entered;
        if (!entered || entered == sampled) continue;
        double ms = (mach_absolute_time() - entered) * sp_audio_tb.numer / sp_audio_tb.denom / 1e6;
        if (ms < SP_SLOW_CALLBACK_MS) continue;
        sampled = entered;
        samples++;
        sp_log_audio_stack(ms);
    }
    thread_act_t t = atomic_exchange_explicit(&sp_audio_thread, MACH_PORT_NULL, memory_order_acq_rel);
    if (t != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), t);
    return NULL;
}

static void sp_audio_start_diag_watcher(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        mach_timebase_info(&sp_audio_tb);
        sp_callback_slow = mach_absolute_time();
        pthread_t watcher;
        if (pthread_create(&watcher, NULL, sp_callback_watch, NULL) == 0)
            pthread_detach(watcher);
    });
}

enum { SP_MAX_CALLBACKS = 8 };
static SPRenderCallback sp_callbacks[SP_MAX_CALLBACKS];
static atomic_int sp_ncallbacks;

static SPStatus sp_watched_render(void *refCon, uint32_t *flags, const void *ts, uint32_t bus, uint32_t frames,
                                  void *buffers) {
    SPRenderCallback *cb = refCon;
    static long k;  // callbacks so far (one IO thread calls this)
    static uint64_t last_log, worst, cpu_ns;
    static _Atomic uint64_t slow_ticks;
    static float peak;
    if (k == 0) {
        thread_act_t expected = MACH_PORT_NULL;
        thread_act_t self_port = mach_thread_self();
        if (!atomic_compare_exchange_strong_explicit(&sp_audio_thread, &expected, self_port,
                                                     memory_order_release, memory_order_relaxed))
            mach_port_deallocate(mach_task_self(), self_port);
        slow_ticks = SP_SLOW_CALLBACK_MS * 1000000ull * sp_audio_tb.denom / sp_audio_tb.numer;
    }
    uint64_t t0 = mach_absolute_time(), c0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    atomic_store_explicit(&sp_callback_entered, t0, memory_order_release);
    SPStatus st = cb->proc(cb->refCon, flags, ts, bus, frames, buffers);
    atomic_store_explicit(&sp_callback_entered, 0, memory_order_release);
    uint64_t t1 = mach_absolute_time();
    cpu_ns += clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - c0;
    if (t1 - t0 > worst) worst = t1 - t0;
    if (t1 - t0 > slow_ticks) sp_callback_slow = t1;
    const struct { uint32_t n, pad, channels, bytes; const float *data; } *list = buffers;  // float32, as set
    if (st == 0 && list && list->n && list->data)
        for (uint32_t i = 0; i < list->bytes / sizeof(float); i++) peak = fmaxf(peak, fabsf(list->data[i]));
    if (k == 0 || k % 3000 == 0) {
        SP_LOGF(100, "render callback #%ld: %u frames = %d; since last: %.1f s, %.1f ms cpu, slowest %.2f ms, peak %.3f",
                k, frames, st, last_log ? (t1 - last_log) * sp_audio_tb.numer / sp_audio_tb.denom / 1e9 : 0, cpu_ns / 1e6,
                worst * sp_audio_tb.numer / sp_audio_tb.denom / 1e6, peak);
        last_log = t1;
        worst = cpu_ns = 0;
        peak = 0;
    }
    k++;
    return st;
}

SPStatus sp_AudioUnitSetProperty(void *unit, uint32_t prop, uint32_t scope, uint32_t elem, const void *data, uint32_t size) __asm__("_AudioUnitSetProperty");
SPStatus sp_AudioUnitSetProperty(void *unit, uint32_t prop, uint32_t scope, uint32_t elem, const void *data, uint32_t size) {
    SP_REAL(SPUnitSet, AudioUnitSetProperty);
    SPRenderCallback wrapped;
    if (prop == 23 /* kAudioUnitProperty_SetRenderCallback */ && data && size >= sizeof wrapped &&
        ((const SPRenderCallback *)data)->proc && sp_audio_diag_enabled()) {
        sp_audio_start_diag_watcher();
        int i = atomic_fetch_add(&sp_ncallbacks, 1);
        if (i < SP_MAX_CALLBACKS) {
            sp_callbacks[i] = *(const SPRenderCallback *)data;
            wrapped = (SPRenderCallback){sp_watched_render, &sp_callbacks[i]};
            data = &wrapped;
        }
    }
    SPStatus st;
    const char *how = "";
    if (prop == 2003 /* kAudioOutputUnitProperty_EnableIO */ && scope == 1 /* input */ && data && size >= 4 &&
        *(const uint32_t *)data) {
        // Turning input on is what opens the microphone (see "no microphone"); turning it off is fine.
        st = -10851;  // kAudioUnitErr_InvalidPropertyValue
        how = " (refused: no microphone)";
    } else if (prop == 2000 /* kAudioOutputUnitProperty_CurrentDevice */ && sp_is_rio_unit(unit)) {
        // RemoteIO always plays to the system's current route; there's no device to pick.
        if (data && size >= 4) sp_rio_device = *(const uint32_t *)data;
        st = 0;
        how = " (RemoteIO: ignored)";
    } else if (prop == 8 /* kAudioUnitProperty_StreamFormat */ && sp_is_rio_unit(unit) && data && size >= 40 &&
               *(const double *)data == 0) {
        // The client sets the format it read back, so this only matters if RemoteIO's rate-0 one gets through.
        uint32_t asbd[10];
        memcpy(asbd, data, sizeof asbd);
        sp_audio_session();
        double rate = sp_audio_client_rate();
        memcpy(asbd, &rate, sizeof rate);
        st = real ? real(unit, prop, scope, elem, asbd, sizeof asbd) : -1;
        how = " (RemoteIO: client rate)";
    } else {
        st = real ? real(unit, prop, scope, elem, data, size) : -1;
    }
    char hex[64];
    SP_LOGF(200, "AudioUnitSetProperty(%p, prop %u, scope %u, elem %u, %s) = %d%s", unit, prop, scope, elem,
            sp_hex(data, size, hex), st, how);
    return st;
}

SPStatus sp_AudioUnitRender(void *unit, uint32_t *flags, const void *ts, uint32_t bus, uint32_t frames, void *buffers) __asm__("_AudioUnitRender");
SPStatus sp_AudioUnitRender(void *unit, uint32_t *flags, const void *ts, uint32_t bus, uint32_t frames, void *buffers) {
    SP_REAL(SPUnitRender, AudioUnitRender);
    SPStatus st = real ? real(unit, flags, ts, bus, frames, buffers) : -1;
    SP_LOGF(20, "AudioUnitRender(%p, bus %u, %u frames) = %d", unit, bus, frames, st);
    return st;
}

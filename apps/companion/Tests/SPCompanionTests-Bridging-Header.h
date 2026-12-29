// The launcher's own code the tests run on the Mac (apps/client: Foundation only): its CDN client and its
// bind check, against the companion's BlizzardCDN and BindCheck, its client's checks (sp_slice_problem), its
// addon manager (AddonsTests), the VPN wait and its Config.wtf CVar manager (ConfigPresetsTests).
#import "../../client/spaddons.h"
#import "../../client/spbind.h"
#import "../../client/spcdn.h"
#import "../../client/spconfig.h"
#import "../../client/spconnect.h"
#import "../../client/spgpuident.h"
#import "../../client/spindexes.h"
// The start screen's logo paths (spstartscreen.swift draws them), which StartScreenLogoTests checks against the app icon.
#import "../../client/splogo.h"
// Frame-rate cap and Thermal Saver policy (shims/appkit/spthermal_policy.c), shared by the AppKit shim and launcher Settings.
#import "../../../shims/appkit/spthermal.h"
// Opt-in Performance Overlay formatting and severity mapping (shims/appkit/sphud_format.c), shared by the AppKit shim and launcher Settings.
#import "../../../shims/appkit/sphud.h"
// The on-screen keyboard's paste sanitization, key mapping, and key queue (shims/appkit/spkeyboardpaste.h/.m, Foundation only).
#import "../../../shims/appkit/spkeyboardpaste.h"
// In-game touch menu Quick Controls math, paste routing, menu titles, and persistence helpers (shims/appkit/spquickcontrols.h).
#import "../../../shims/appkit/spquickcontrols.h"
// SP_STAY_CONNECTED's decisions and log text (shims/appkit/spstay.h).
#import "../../../shims/appkit/spstay.h"
// Direct macOS test harness compiling production shims/appkit/spthermal.m for live uncap/drain verification.
#import "ThermalRuntimeHarness.h"
// Direct macOS test harness compiling production shims/appkit/spgpu.m for background GPU pause/drain tests.
#import "GpuBackgroundHarness.h"
// Which button the client's question about new hardware gets in a start that uses SP_GPU_IDENT (GpuIdentTests).
#import "../../../shims/appkit/spgpualert.h"

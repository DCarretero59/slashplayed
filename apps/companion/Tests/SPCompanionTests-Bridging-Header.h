// The launcher's own code the tests run on the Mac (apps/client: Foundation only): its CDN client and its
// bind check, against the companion's BlizzardCDN and BindCheck, its client's checks (sp_slice_problem), and its
// addon manager (AddonsTests).
#import "../../client/spaddons.h"
#import "../../client/spbind.h"
#import "../../client/spcdn.h"
// The start screen's logo paths (spstartscreen.swift draws them), which StartScreenLogoTests checks against the app icon.
#import "../../client/splogo.h"
// Frame-rate cap and Thermal Saver policy (shims/appkit/spthermal_policy.c), shared by the AppKit shim and launcher Settings.
#import "../../../shims/appkit/spthermal.h"
// The on-screen keyboard's paste sanitization, key mapping, and key queue (shims/appkit/spkeyboardpaste.h/.m, Foundation only).
#import "../../../shims/appkit/spkeyboardpaste.h"

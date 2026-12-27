// The launcher's own code the tests run on the Mac (apps/client: Foundation only): its CDN client and its
// bind check, against the companion's BlizzardCDN and BindCheck, its client's checks (sp_slice_problem), its
// addon manager (AddonsTests), and the VPN wait's connects (VPNConnectTests).
#import "../../client/spaddons.h"
#import "../../client/spbind.h"
#import "../../client/spcdn.h"
#import "../../client/spconnect.h"
// The start screen's logo paths (spstartscreen.swift draws them), which StartScreenLogoTests checks against the app icon.
#import "../../client/splogo.h"

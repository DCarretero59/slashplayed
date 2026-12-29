// Which button an alert of the client's is answered with, as there's no alert UI (spuikit.m's NSAlert): the first,
// always, but for one question in a start that uses SP_GPU_IDENT (../ident/spgpuident.h).
//
// The client asks whether to reload its default settings when it finds other graphics hardware than before, which is what
// that experiment shows it. The first button says yes, and would replace the person's graphics settings unseen. So a
// two-button alert that speaks of hardware, in any of the game's languages, gets the second there. Foundation only: its
// test is in the companion's GpuIdentTests.
#import <Foundation/Foundation.h>
#include <stdlib.h>
#include <string.h>

static inline NSInteger sp_alert_button(NSString *message, NSString *info, NSUInteger buttons) {
    const char *on = getenv("SP_GPU_IDENT_START");
    if (!on || strcmp(on, "apple") || buttons != 2) return 0;
    NSString *text = [NSString stringWithFormat:@"%@ %@", message ?: @"", info ?: @""];
    for (NSString *word in @[@"hardware", @"matériel", @"оборудован", @"аппаратн", @"하드웨어", @"硬件", @"硬體", @"ハードウェア"])
        if ([text rangeOfString:word options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound) return 1;
    return 0;
}

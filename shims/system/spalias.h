// The client's __TEXT and the read-write alias its code is written through (spsystem.c; how that works:
// docs/internals/loading.md). The one place that writes through the alias once the client runs, and what stops
// its pages from counting twice. Apart from spsystem.c so test/alias.c can make the kernel's calls fail.
#ifndef SP_ALIAS_H
#define SP_ALIAS_H
#include <mach/mach.h>
#include <os/lock.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

static uintptr_t text, text_len, text_w;
static os_unfair_lock text_w_lock = OS_UNFAIR_LOCK_INIT;  // held while text_w's mapping is written or changed

static int in_text(uintptr_t a, size_t len) { return a >= text && len <= text_len && a - text <= text_len - len; }

// Whether it wrote. Not when dst isn't in __TEXT, or there's no alias.
static bool spa_write(void *dst, const void *src, size_t n) {
    if (!in_text((uintptr_t)dst, n)) return false;
    os_unfair_lock_lock(&text_w_lock);
    uintptr_t w = text_w;
    if (w) memcpy((void *)(w + ((uintptr_t)dst - text)), src, n);
    os_unfair_lock_unlock(&text_w_lock);
    return w != 0;
}

// The footprint counts a page once for each mapping of it that was touched, so the client's code counted twice.
// This drops the alias's page table entries: no access, then read-write again at the same address. The alias stays
// usable, and a later write counts only the pages it touches, so nothing has to be reopened first. The code's own
// mapping isn't changed. False, with the alias as it was, when the kernel refuses.
static bool spa_release(void) {
    os_unfair_lock_lock(&text_w_lock);
    kern_return_t dropped = KERN_INVALID_ADDRESS, back = KERN_SUCCESS;
    if (text_w) {
        dropped = vm_protect(mach_task_self(), text_w, text_len, FALSE, VM_PROT_NONE);
        // Whatever that said: a refusal may come after part of the range.
        back = vm_protect(mach_task_self(), text_w, text_len, FALSE, VM_PROT_READ | VM_PROT_WRITE);
        if (back) {  // never seen: the alias made again in its place, as the loader made it
            vm_address_t w = text_w;
            vm_prot_t cur, max;
            back = vm_remap(mach_task_self(), &w, text_len, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, mach_task_self(), text, FALSE,
                            &cur, &max, VM_INHERIT_NONE);
            if (!back) back = vm_protect(mach_task_self(), w, text_len, FALSE, VM_PROT_READ | VM_PROT_WRITE);
            if (back) text_w = 0;  // so a write is refused with a reason (sp_mprotect), not a fault
        }
    }
    os_unfair_lock_unlock(&text_w_lock);
    return !dropped && !back;
}
#endif

// One stopped look at another thread's stack: the program counter, the link register, and the return
// addresses up its frame pointers. Shared by the stall report (spuikit.m) and the hitch watcher (sphitch.m).
//
// The thread may be stopped anywhere, inside malloc's or dyld's lock too. So between thread_suspend and
// thread_resume nothing here allocates, locks, logs, or looks a symbol up: only kernel calls, and memory
// the caller made and touched beforehand. A caller must keep to the same until this returns.
#ifndef SP_STACK_H
#define SP_STACK_H

#include <mach/mach.h>
#include <stdint.h>
#include <time.h>

#define SP_STACK_FRAMES 64
#define SP_STACK_PAGE 16384

// Fills pcs (pc, lr, then the callers, innermost first) and returns how many; 0 when the thread couldn't be
// stopped or read. held: how long it was stopped, ns, the calls to stop and resume it included.
// page: SP_STACK_PAGE bytes of the caller's, already touched. The stack is copied from a frame to its page's
// end at once, so most frames need no kernel call of their own, which is most of the time a thread is stopped.
// Reading through the kernel, not the pointer, means a bad frame pointer ends the walk instead of the game.
static int sp_stack_sample(thread_act_t thread, uintptr_t pcs[SP_STACK_FRAMES], uint8_t *page, uint64_t *held) {
    arm_thread_state64_t st;
    mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
    int n = 0;
    uint64_t stopped = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (thread_suspend(thread) != KERN_SUCCESS) return 0;
    if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&st, &count) == KERN_SUCCESS) {
        pcs[n++] = (uintptr_t)arm_thread_state64_get_pc(st);
        pcs[n++] = (uintptr_t)arm_thread_state64_get_lr(st);
        uintptr_t fp = (uintptr_t)arm_thread_state64_get_fp(st), from = 0, to = 0;  // page holds [from, to)
        while (fp && n < SP_STACK_FRAMES && !(fp & 7)) {
            if (fp < from || fp + 16 > to) {
                vm_size_t size = SP_STACK_PAGE - (fp & (SP_STACK_PAGE - 1)), got;
                if (size < 16 || vm_read_overwrite(mach_task_self(), fp, size, (vm_address_t)page, &got)) break;
                from = fp, to = fp + size;
            }
            const uintptr_t *frame = (const uintptr_t *)(page + (fp - from));
            if (!frame[1]) break;
            pcs[n++] = frame[1];
            if (frame[0] <= fp) break;
            fp = frame[0];
        }
    }
    thread_resume(thread);
    *held = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - stopped;
    return n;
}

#endif

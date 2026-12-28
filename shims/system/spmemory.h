// What the footprint is made of, as one line for the log: spstats.m's every 30 s, and spsystem.c's two at the
// client's start. Read with task_info, which takes no malloc lock, so no thread that allocates waits for it.
// malloc_zone_statistics isn't used for that reason: docs/internals/shims.md has what it cost.
#ifndef SP_MEMORY_H
#define SP_MEMORY_H
#include <mach/mach.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

// Zeros for what this system's task_info doesn't have.
static inline bool spm_read(task_vm_info_data_t *vm) {
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    memset(vm, 0, sizeof *vm);
    return task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)vm, &count) == KERN_SUCCESS;
}

static inline unsigned long long spm_mb(int64_t bytes) { return bytes > 0 ? (unsigned long long)bytes >> 20 : 0; }

// Never "stats: ", "lifecycle: ", or "peak" in it: the log summaries (DeviceLogs.swift, pull-logs.sh) look for those.
static inline void spm_text(const task_vm_info_data_t *vm, const char *when, char *out, size_t size) {
    snprintf(out, size, "memory parts%s%s: footprint %llu MB | graphics %llu (compressed %llu), internal %llu, compressed %llu, "
             "purgeable in use %llu | not in it: external %llu, reusable %llu",
             *when ? ", " : "", when, spm_mb((int64_t)vm->phys_footprint), spm_mb(vm->ledger_tag_graphics_footprint),
             spm_mb(vm->ledger_tag_graphics_footprint_compressed), spm_mb((int64_t)vm->internal), spm_mb((int64_t)vm->compressed),
             spm_mb(vm->ledger_purgeable_nonvolatile), spm_mb((int64_t)vm->external), spm_mb((int64_t)vm->reusable));
}
#endif

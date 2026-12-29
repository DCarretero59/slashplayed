// SP_CPU_COUNT=N: opt-in core-count override for the client's own queries (sysctl, sysctlbyname,
// sysconf, and NSProcessInfo processorCount/activeProcessorCount). Off by default.
// Pure C policy shared by shims/system/spsystem.c and shims/ident/spfoundation.m.
#ifndef SP_CPU_COUNT_H
#define SP_CPU_COUNT_H

#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    int override;        // 0 = off; otherwise 2..real_total
    int real_total;      // real hw.ncpu
    int real_nperflevels;
    int real_p0;
    int real_p1;
    int nperflevels;     // reported hw.nperflevels (1 or 2 when real_nperflevels >= 2)
    int p0;              // reported hw.perflevel0.*
    int p1;              // reported hw.perflevel1.*
} sp_cpu_config;

// Parses SP_CPU_COUNT against the host's real core topology.
// Returns:  0 if env is NULL (unset, silent),
//           1 if valid (2 <= N <= real_total; out->override = N with perflevel split),
//          -1 if invalid (out->override = 0; caller logs that it was ignored).
static inline int sp_cpu_parse(const char *env, int real_total, int real_nperflevels,
                               int real_p0, int real_p1, sp_cpu_config *out) {
    *out = (sp_cpu_config){
        .override = 0,
        .real_total = real_total,
        .real_nperflevels = real_nperflevels,
        .real_p0 = real_p0,
        .real_p1 = real_p1,
    };
    if (!env) return 0;
    if (env[0] < '0' || env[0] > '9' || real_total < 2) return -1;
    errno = 0;
    char *end = NULL;
    long v = strtol(env, &end, 10);
    if (errno != 0 || end == env || *end != '\0' || v < 2 || v > real_total) return -1;

    out->override = (int)v;
    if (real_nperflevels >= 2 && real_p0 > 0 && real_p1 > 0) {
        // Keep performance (fast) cores first, then fill the rest from efficiency (slow) cores.
        // If all reported cores fit in perflevel0, report 1 perflevel (and 0 for perflevel1).
        out->p0 = ((int)v < real_p0) ? (int)v : real_p0;
        out->p1 = (int)v - out->p0;
        if (out->p1 > real_p1) out->p1 = real_p1;
        out->nperflevels = (out->p1 > 0) ? 2 : 1;
    } else if (real_nperflevels == 1) {
        out->p0 = (int)v;
        out->p1 = 0;
        out->nperflevels = 1;
    } else {
        out->p0 = (int)v;
        out->p1 = 0;
        out->nperflevels = 0;
    }
    return 1;
}

// Slot indices for once-per-name logging (fits in uint32_t bitmask).
enum {
    SP_CPU_SLOT_HW_NCPU = 0,
    SP_CPU_SLOT_HW_ACTIVECPU,
    SP_CPU_SLOT_HW_LOGICALCPU,
    SP_CPU_SLOT_HW_LOGICALCPU_MAX,
    SP_CPU_SLOT_HW_PHYSICALCPU,
    SP_CPU_SLOT_HW_PHYSICALCPU_MAX,
    SP_CPU_SLOT_HW_NPERFLEVELS,
    SP_CPU_SLOT_P0_LOGICALCPU,
    SP_CPU_SLOT_P0_LOGICALCPU_MAX,
    SP_CPU_SLOT_P0_PHYSICALCPU,
    SP_CPU_SLOT_P0_PHYSICALCPU_MAX,
    SP_CPU_SLOT_P1_LOGICALCPU,
    SP_CPU_SLOT_P1_LOGICALCPU_MAX,
    SP_CPU_SLOT_P1_PHYSICALCPU,
    SP_CPU_SLOT_P1_PHYSICALCPU_MAX,
    SP_CPU_SLOT_MACHDEP_CORE_COUNT,
    SP_CPU_SLOT_MACHDEP_THREAD_COUNT,
    SP_CPU_SLOT_MACHDEP_CORES_PER_PKG,
    SP_CPU_SLOT_MIB_NCPU,
    SP_CPU_SLOT_MIB_AVAILCPU,
    SP_CPU_SLOT_SC_CONF,
    SP_CPU_SLOT_SC_ONLN,
};

// Maps a sysctl name to its overridden integer value and log slot.
// Returns false for unknown names or perflevels that don't exist on this host.
static inline bool sp_cpu_lookup_sysctl(const sp_cpu_config *cfg, const char *name, int *out_val, int *out_slot) {
    if (!cfg || cfg->override <= 0 || !name) return false;
    if (strncmp(name, "hw.", 3) == 0) {
        const char *k = name + 3;
        if (strcmp(k, "ncpu") == 0) { *out_val = cfg->override; *out_slot = SP_CPU_SLOT_HW_NCPU; return true; }
        if (strcmp(k, "activecpu") == 0) { *out_val = cfg->override; *out_slot = SP_CPU_SLOT_HW_ACTIVECPU; return true; }
        if (strcmp(k, "logicalcpu") == 0) { *out_val = cfg->override; *out_slot = SP_CPU_SLOT_HW_LOGICALCPU; return true; }
        if (strcmp(k, "logicalcpu_max") == 0) { *out_val = cfg->override; *out_slot = SP_CPU_SLOT_HW_LOGICALCPU_MAX; return true; }
        if (strcmp(k, "physicalcpu") == 0) { *out_val = cfg->override; *out_slot = SP_CPU_SLOT_HW_PHYSICALCPU; return true; }
        if (strcmp(k, "physicalcpu_max") == 0) { *out_val = cfg->override; *out_slot = SP_CPU_SLOT_HW_PHYSICALCPU_MAX; return true; }
        if (strcmp(k, "nperflevels") == 0 && cfg->real_nperflevels > 0) {
            *out_val = cfg->nperflevels; *out_slot = SP_CPU_SLOT_HW_NPERFLEVELS; return true;
        }
        if (strncmp(k, "perflevel0.", 11) == 0 && cfg->real_nperflevels >= 1) {
            const char *p = k + 11;
            if (strcmp(p, "logicalcpu") == 0) { *out_val = cfg->p0; *out_slot = SP_CPU_SLOT_P0_LOGICALCPU; return true; }
            if (strcmp(p, "logicalcpu_max") == 0) { *out_val = cfg->p0; *out_slot = SP_CPU_SLOT_P0_LOGICALCPU_MAX; return true; }
            if (strcmp(p, "physicalcpu") == 0) { *out_val = cfg->p0; *out_slot = SP_CPU_SLOT_P0_PHYSICALCPU; return true; }
            if (strcmp(p, "physicalcpu_max") == 0) { *out_val = cfg->p0; *out_slot = SP_CPU_SLOT_P0_PHYSICALCPU_MAX; return true; }
        }
        if (strncmp(k, "perflevel1.", 11) == 0 && cfg->real_nperflevels >= 2) {
            const char *p = k + 11;
            if (strcmp(p, "logicalcpu") == 0) { *out_val = cfg->p1; *out_slot = SP_CPU_SLOT_P1_LOGICALCPU; return true; }
            if (strcmp(p, "logicalcpu_max") == 0) { *out_val = cfg->p1; *out_slot = SP_CPU_SLOT_P1_LOGICALCPU_MAX; return true; }
            if (strcmp(p, "physicalcpu") == 0) { *out_val = cfg->p1; *out_slot = SP_CPU_SLOT_P1_PHYSICALCPU; return true; }
            if (strcmp(p, "physicalcpu_max") == 0) { *out_val = cfg->p1; *out_slot = SP_CPU_SLOT_P1_PHYSICALCPU_MAX; return true; }
        }
        return false;
    }
    if (strncmp(name, "machdep.cpu.", 12) == 0) {
        const char *k = name + 12;
        if (strcmp(k, "core_count") == 0) { *out_val = cfg->override; *out_slot = SP_CPU_SLOT_MACHDEP_CORE_COUNT; return true; }
        if (strcmp(k, "thread_count") == 0) { *out_val = cfg->override; *out_slot = SP_CPU_SLOT_MACHDEP_THREAD_COUNT; return true; }
        if (strcmp(k, "cores_per_package") == 0) { *out_val = cfg->override; *out_slot = SP_CPU_SLOT_MACHDEP_CORES_PER_PKG; return true; }
    }
    return false;
}

#endif

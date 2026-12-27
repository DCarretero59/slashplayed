// Calls a thread-local's accessor as the compiler does (the descriptor in x0, its first word called) with
// every register set, and says what each held afterwards. For tlv.c and the toy.
#pragma once
#include <stdint.h>
#include <string.h>

typedef struct {
    uint64_t x[32];     // x1-x15 and x19-x28 are used; x16, x17, and x30 are the accessor's to change, x18 the OS's
    uint64_t q[32][2];
    uint64_t nzcv;
    uint64_t sp_moved;  // out: sp less x29, 0 when both came back
} SPTlvRegs;

#ifdef __cplusplus
extern "C"
#endif
void *sp_tlv_call(const void *descriptor, const SPTlvRegs *in, SPTlvRegs *out);

// One call with a different value in every register. Returns the storage, or NULL when a register the ABI
// preserves changed (`which` says the first). The flags aren't preserved by the ABI, but the fast path has no
// reason to touch them: `flags` checks them too.
static inline void *sp_tlv_checked(const void *descriptor, int flags, const char **which) {
    static const char *const xs[] = {"x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13",
        "x14", "x15", "x16", "x17", "x18", "x19", "x20", "x21", "x22", "x23", "x24", "x25", "x26", "x27", "x28"};
    static const char *const qs[] = {"q0", "q1", "q2", "q3", "q4", "q5", "q6", "q7", "q8", "q9", "q10", "q11", "q12", "q13",
        "q14", "q15", "q16", "q17", "q18", "q19", "q20", "q21", "q22", "q23", "q24", "q25", "q26", "q27", "q28", "q29",
        "q30", "q31"};
    SPTlvRegs in, out;
    memset(&in, 0, sizeof in);
    memset(&out, 0, sizeof out);
    for (int i = 0; i < 32; i++) {
        in.x[i] = 0x1111000000000000ull + (uint64_t)i * 0x0101010101ull;
        in.q[i][0] = 0x2222000000000000ull + (uint64_t)i * 0x0101010101ull;
        in.q[i][1] = 0x3333000000000000ull + (uint64_t)i * 0x0101010101ull;  // the half a plain call may lose
    }
    in.nzcv = 0xb0000000;
    void *r = sp_tlv_call(descriptor, &in, &out);
    *which = NULL;
    for (int i = 1; i < 29; i++)
        if ((i < 16 || i > 18) && in.x[i] != out.x[i] && !*which) *which = xs[i];
    for (int i = 0; i < 32; i++)
        if ((in.q[i][0] != out.q[i][0] || in.q[i][1] != out.q[i][1]) && !*which) *which = qs[i];
    if (out.sp_moved && !*which) *which = "sp or x29";
    if (flags && in.nzcv != out.nzcv && !*which) *which = "the flags";
    return *which ? NULL : r;
}

// Darwin arm64 TLV ABI: x0 = the descriptor, returns its storage in x0; every other register survives.
// x16/x17 are scratch by the ABI.
//
// The fast path is dyld's own (__tlv_get_addr in its libdyld/threadLocalHelpers.s, one source for macOS, iOS,
// and visionOS; iOS 27.0's and 27.3.1's libdyld have the same instructions): the thread's array of pthread
// values is at TPIDRRO_EL0 less its low three bits, and our key's entry is the thread's storage. Three
// differences: the key comes from spguest_tlv_slot, not the descriptor; 0 there (no key yet, or the load's
// check failed: spguest.c) means the slow path; and the slow path saves q8-q31 too. The slow path is a thread's
// first access, and every access while the slot is 0. From Tolkara's GuestTLSArm64.S (MIT).
//
// Why not a thread-local of the launcher's own, read through dyld's accessor, which would need no layout: dyld
// allocates that on a thread's first access and saves only q0-q7 around the allocator, so the guest's other
// vector registers could change there, and whether they do depends on the path the allocator takes. ASan's does.
#if defined(__aarch64__)
.text
.p2align 2

.macro thread_values reg
    mrs \reg, TPIDRRO_EL0
    and \reg, \reg, #0xfffffffffffffff8
.endm

// uintptr_t spguest_tlv_slot_address(uint64_t key): where the fast path reads, for the load's check of it.
.globl _spguest_tlv_slot_address
.private_extern _spguest_tlv_slot_address
_spguest_tlv_slot_address:
    thread_values x17
    add x0, x17, x0, lsl #3
    ret

.p2align 6  // in one cache line wherever the linker puts it: 1.26 ns an access on an M4, and 1.48 split over two
.globl _spguest_tlv_bootstrap
_spguest_tlv_bootstrap:
    adrp x16, _spguest_tlv_slot@PAGE
    ldr x16, [x16, _spguest_tlv_slot@PAGEOFF]
    cbz x16, Lslow
    thread_values x17
    ldr x17, [x17, x16, lsl #3]
    cbz x17, Lslow
    ldr x16, [x0, #16]
    add x0, x17, x16
    ret

Lslow:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    sub sp, sp, #640
    stp x1, x2, [sp, #0]
    stp x3, x4, [sp, #16]
    stp x5, x6, [sp, #32]
    stp x7, x8, [sp, #48]
    stp x9, x10, [sp, #64]
    stp x11, x12, [sp, #80]
    stp x13, x14, [sp, #96]
    stp x15, x16, [sp, #112]
    stp q0, q1, [sp, #128]
    stp q2, q3, [sp, #160]
    stp q4, q5, [sp, #192]
    stp q6, q7, [sp, #224]
    stp q8, q9, [sp, #256]
    stp q10, q11, [sp, #288]
    stp q12, q13, [sp, #320]
    stp q14, q15, [sp, #352]
    stp q16, q17, [sp, #384]
    stp q18, q19, [sp, #416]
    stp q20, q21, [sp, #448]
    stp q22, q23, [sp, #480]
    stp q24, q25, [sp, #512]
    stp q26, q27, [sp, #544]
    stp q28, q29, [sp, #576]
    stp q30, q31, [sp, #608]
    bl _spguest_tlv_address
    ldp q0, q1, [sp, #128]
    ldp q2, q3, [sp, #160]
    ldp q4, q5, [sp, #192]
    ldp q6, q7, [sp, #224]
    ldp q8, q9, [sp, #256]
    ldp q10, q11, [sp, #288]
    ldp q12, q13, [sp, #320]
    ldp q14, q15, [sp, #352]
    ldp q16, q17, [sp, #384]
    ldp q18, q19, [sp, #416]
    ldp q20, q21, [sp, #448]
    ldp q22, q23, [sp, #480]
    ldp q24, q25, [sp, #512]
    ldp q26, q27, [sp, #544]
    ldp q28, q29, [sp, #576]
    ldp q30, q31, [sp, #608]
    ldp x1, x2, [sp, #0]
    ldp x3, x4, [sp, #16]
    ldp x5, x6, [sp, #32]
    ldp x7, x8, [sp, #48]
    ldp x9, x10, [sp, #64]
    ldp x11, x12, [sp, #80]
    ldp x13, x14, [sp, #96]
    ldp x15, x16, [sp, #112]
    add sp, sp, #640
    ldp x29, x30, [sp], #16
    ret
#endif

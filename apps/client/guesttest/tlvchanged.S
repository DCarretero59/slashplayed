#if defined(__aarch64__)
.text
.p2align 2
// uint64_t sp_tlv_changed(accessor, descriptor, void **storage), for tlv.c and the toy: calls the accessor with a value in every
// register the ABI has it preserve, and returns those it changed: bit n for x<n>, bit 32 + n for q<n>.
.globl _sp_tlv_changed
_sp_tlv_changed:
    stp x29, x30, [sp, #-176]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    stp x25, x26, [sp, #64]
    stp x27, x28, [sp, #80]
    stp d8, d9, [sp, #96]
    stp d10, d11, [sp, #112]
    stp d12, d13, [sp, #128]
    stp d14, d15, [sp, #144]
    str x2, [sp, #160]
    mov x16, x0
    mov x0, x1
.irp n, 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,19,20,21,22,23,24,25,26,27,28
    movz x\n, #(0x1000 + \n), lsl #48
    movk x\n, #\n
.endr
.irp n, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    movi v\n\().16b, #(\n + 1)
.endr
    blr x16
    mov x17, #0
.irp n, 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,19,20,21,22,23,24,25,26,27,28
    movz x16, #(0x1000 + \n), lsl #48
    movk x16, #\n
    cmp x\n, x16
    cset x16, ne
    orr x17, x17, x16, lsl #\n
.endr
    mov x16, sp
    cmp x29, x16
    cset x16, ne
    orr x17, x17, x16, lsl #29
    mov x3, #0
    mov x4, #0x0101010101010101
.irp n, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    add x3, x3, x4
    umov x1, v\n\().d[0]
    umov x2, v\n\().d[1]
    cmp x1, x3
    ccmp x2, x3, #0, eq
    cset x1, ne
    orr x17, x17, x1, lsl #(32 + \n)
.endr
    ldr x1, [sp, #160]
    str x0, [x1]
    mov x0, x17
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x23, x24, [sp, #48]
    ldp x25, x26, [sp, #64]
    ldp x27, x28, [sp, #80]
    ldp d8, d9, [sp, #96]
    ldp d10, d11, [sp, #112]
    ldp d12, d13, [sp, #128]
    ldp d14, d15, [sp, #144]
    ldp x29, x30, [sp], #176
    ret
#endif

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// AArch64 exception vector table + context save/restore.
//
// Layout of the frame handed to Swift (exception_handler(frame, vector)),
// 8-byte slots:  [0..30] x0..x30   [31] sp (at exception)  [32] elr
//                [33] spsr         [34] esr                [35] far
// 36 * 8 = 288 bytes, 16-aligned.
//
// ELR/SPSR/ESR/FAR are read from the *_EL2 or *_EL1 copies depending on
// CurrentEL, so the same table serves both an EL2 monitor and EL1 payload
// code without VHE register redirection.

#define FRAME_SIZE 288
#define F_SP   (31*8)
#define F_ELR  (32*8)
#define F_SPSR (33*8)
#define F_ESR  (34*8)
#define F_FAR  (35*8)

    .macro SAVE_CONTEXT
    sub     sp, sp, #FRAME_SIZE
    stp     x0,  x1,  [sp, #0*8]
    stp     x2,  x3,  [sp, #2*8]
    stp     x4,  x5,  [sp, #4*8]
    stp     x6,  x7,  [sp, #6*8]
    stp     x8,  x9,  [sp, #8*8]
    stp     x10, x11, [sp, #10*8]
    stp     x12, x13, [sp, #12*8]
    stp     x14, x15, [sp, #14*8]
    stp     x16, x17, [sp, #16*8]
    stp     x18, x19, [sp, #18*8]
    stp     x20, x21, [sp, #20*8]
    stp     x22, x23, [sp, #22*8]
    stp     x24, x25, [sp, #24*8]
    stp     x26, x27, [sp, #26*8]
    stp     x28, x29, [sp, #28*8]
    add     x1, sp, #FRAME_SIZE
    stp     x30, x1,  [sp, #30*8]        // x30, original sp
    mrs     x9, currentel
    cmp     x9, #(2 << 2)
    b.ne    1f
    mrs     x2, elr_el2
    mrs     x3, spsr_el2
    mrs     x4, esr_el2
    mrs     x5, far_el2
    b       2f
1:  mrs     x2, elr_el1
    mrs     x3, spsr_el1
    mrs     x4, esr_el1
    mrs     x5, far_el1
2:  stp     x2, x3, [sp, #F_ELR]
    stp     x4, x5, [sp, #F_ESR]
    .endm

    .macro RESTORE_CONTEXT
    ldp     x2, x3, [sp, #F_ELR]
    mrs     x9, currentel
    cmp     x9, #(2 << 2)
    b.ne    1f
    msr     elr_el2, x2
    msr     spsr_el2, x3
    b       2f
1:  msr     elr_el1, x2
    msr     spsr_el1, x3
2:  ldp     x0,  x1,  [sp, #0*8]
    ldp     x2,  x3,  [sp, #2*8]
    ldp     x4,  x5,  [sp, #4*8]
    ldp     x6,  x7,  [sp, #6*8]
    ldp     x8,  x9,  [sp, #8*8]
    ldp     x10, x11, [sp, #10*8]
    ldp     x12, x13, [sp, #12*8]
    ldp     x14, x15, [sp, #14*8]
    ldp     x16, x17, [sp, #16*8]
    ldp     x18, x19, [sp, #18*8]
    ldp     x20, x21, [sp, #20*8]
    ldp     x22, x23, [sp, #22*8]
    ldp     x24, x25, [sp, #24*8]
    ldp     x26, x27, [sp, #26*8]
    ldp     x28, x29, [sp, #28*8]
    ldr     x30,      [sp, #30*8]
    add     sp, sp, #FRAME_SIZE
    .endm

    // One vector slot is only 0x80 bytes: branch out to the body below.
    .macro VENTRY idx
    .align 7
    b       vector_body_\idx
    .endm

    .macro VBODY idx
vector_body_\idx:
    SAVE_CONTEXT
    mov     x0, sp
    mov     x1, #\idx
    bl      exception_handler
    RESTORE_CONTEXT
    eret
    .endm

    .section .text.vectors, "ax"
    .align 11
    .globl exception_vectors
exception_vectors:
    VENTRY 0        // current EL, SP0: sync
    VENTRY 1        //                  irq
    VENTRY 2        //                  fiq
    VENTRY 3        //                  serror
    VENTRY 4        // current EL, SPx: sync
    VENTRY 5        //                  irq
    VENTRY 6        //                  fiq
    VENTRY 7        //                  serror
    VENTRY 8        // lower EL, AArch64: sync
    VENTRY 9        //                    irq
    VENTRY 10       //                    fiq
    VENTRY 11       //                    serror
    VENTRY 12       // lower EL, AArch32: sync
    VENTRY 13       //                    irq
    VENTRY 14       //                    fiq
    VENTRY 15       //                    serror

    .align 2
    VBODY 0
    VBODY 1
    VBODY 2
    VBODY 3
    VBODY 4
    VBODY 5
    VBODY 6
    VBODY 7
    VBODY 8
    VBODY 9
    VBODY 10
    VBODY 11
    VBODY 12
    VBODY 13
    VBODY 14
    VBODY 15

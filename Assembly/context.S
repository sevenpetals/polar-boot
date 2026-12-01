// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// EL2 <-> EL1 transitions.
//
// cpu_enter_el1(entry, arg, sp_el1): save EL2 callee-saved state, eret into
// AArch64 EL1h at `entry` with x0 = arg, interrupts masked. Returns (with the
// value passed to cpu_el2_resume) when EL2 code decides to come back — from
// inside an exception handler, so the handler's frame is simply discarded.

    .text
    .macro FN name
    .globl \name
    .type \name, %function
\name:
    .endm

// guest_ldp(addr, out): load a 64-bit pair from `addr` into out[0]/out[1].
// A pair access, so ARM leaves ESR.ISS.ISV == 0 — used by the demo guest to
// exercise the MMIO-trace instruction decoder (the ISV==0 fallback path).
FN guest_ldp                            // x0 = addr, x1 = out[2]
    ldp     x2, x3, [x0]
    stp     x2, x3, [x1]
    ret

FN cpu_enter_el1                        // x0 = entry, x1 = arg, x2 = sp_el1
    adrp    x9, el2_saved_context
    add     x9, x9, :lo12:el2_saved_context
    stp     x19, x20, [x9, #0]
    stp     x21, x22, [x9, #16]
    stp     x23, x24, [x9, #32]
    stp     x25, x26, [x9, #48]
    stp     x27, x28, [x9, #64]
    stp     x29, x30, [x9, #80]
    mov     x10, sp
    str     x10, [x9, #96]
    msr     sp_el1, x2
    msr     elr_el2, x0
    mov     x10, #0x3c5                 // EL1h, D A I F masked
    msr     spsr_el2, x10
    mov     x0, x1
    isb
    eret

FN cpu_el2_resume                       // x0 = value returned by cpu_enter_el1
    adrp    x9, el2_saved_context
    add     x9, x9, :lo12:el2_saved_context
    ldp     x19, x20, [x9, #0]
    ldp     x21, x22, [x9, #16]
    ldp     x23, x24, [x9, #32]
    ldp     x25, x26, [x9, #48]
    ldp     x27, x28, [x9, #64]
    ldp     x29, x30, [x9, #80]
    ldr     x10, [x9, #96]
    mov     sp, x10
    ret

FN cpu_hvc                              // (x0..x3) -> x0, hypercall to EL2
    hvc     #0
    ret

    .bss
    .align  4
el2_saved_context:
    .skip   104

    .text
// Clean and invalidate every data cache to the point of coherency, by
// set/way. With the caches already off, this is what pushes everything we
// wrote out to memory: otherwise a dirty line of ours can be evicted later,
// on top of a payload that has its own idea of what that address is for.
// The architected sequence, as in m1n1's memory_asm.S and ARM Trusted
// Firmware. Clobbers x0-x11, x16, x17.
FN cpu_dcache_flush_all
    mrs     x0, clidr_el1
    ubfx    x3, x0, #24, #3             // level of coherency
    lsl     x3, x3, #1                  // counting by twos, like csselr
    cbz     x3, 5f
    mov     x10, xzr
    mov     w8, #1
1:  add     x2, x10, x10, lsr #1        // three bits of type per level
    lsr     x1, x0, x2
    and     x1, x1, #7
    cmp     x1, #2                      // no cache, or instruction only
    b.lo    4f
    msr     csselr_el1, x10
    isb
    mrs     x1, ccsidr_el1
    and     x2, x1, #7
    add     x2, x2, #4                  // log2 of the line length
    ubfx    x4, x1, #3, #10             // highest way
    clz     w5, w4                      // where the way field starts
    lsl     w9, w4, w5
    lsl     w16, w8, w5                 // and what one way is worth
    orr     w9, w10, w9                 // level and way together
    ubfx    w6, w1, #13, #15            // highest set
    lsl     w17, w8, w2                 // what one set is worth
    dsb     sy
2:  lsl     w7, w6, w2
3:  orr     w11, w9, w7
    dc      cisw, x11
    subs    w7, w7, w17
    b.hs    3b
    subs    x9, x9, x16                 // the way field borrows into nothing
    b.hs    2b
4:  add     x10, x10, #2
    cmp     x3, x10
    b.hi    1b
5:  msr     csselr_el1, xzr
    dsb     sy
    isb
    ret

// cpu_boot_payload(entry, x0): final handoff. Caller has cleaned the payload
// to PoC. Turn off EL2 MMU and caches (we are identity mapped, so the code
// keeps running), push our own dirty lines out, invalidate I-cache and TLBs,
// and jump with the AArch64 Linux boot register contract: x0 = DTB, x1-x3 =
// 0, interrupts masked.
FN cpu_boot_payload                     // x0 = entry, x1 = arg (x0 for the payload)
    msr     daifset, #0xf
    mov     x19, x0
    mov     x20, x1
    dsb     sy
    mrs     x11, sctlr_el2
    bic     x11, x11, #(1 << 0)         // M
    bic     x11, x11, #(1 << 2)         // C
    bic     x11, x11, #(1 << 12)        // I
    msr     sctlr_el2, x11
    isb
    bl      cpu_dcache_flush_all        // nothing of ours is still in a cache
    tlbi    alle2
    ic      iallu
    dsb     sy
    isb
    mov     x0, x20
    mov     x1, xzr
    mov     x2, xzr
    mov     x3, xzr
    br      x19

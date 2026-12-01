// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// polar-boot boot entry, doubling as an AArch64 Linux `Image` header so that
// QEMU -kernel and m1n1's kernel loader accept the raw binary.
//
// Preconditions (Linux boot protocol): EL2 or EL1, MMU off, D-cache off or
// cleaned, x0 = DTB physical address (0 if the loader has none), x1-x3 = 0.

#define IMAGE_FLAG_LE           0
#define IMAGE_FLAG_PAGE_16K     (2 << 1)
#define IMAGE_FLAG_ANYWHERE     (1 << 3)

// EARLY_DEBUG=1 prints one letter per boot stage straight to the Apple UART,
// before anything else exists. It is the only way to see where a hand-over
// dies when the machine goes silent: A entered, B this is core 0, C
// relocated, D stack and .bss ready, E calling Swift.
//
// Which UART is a property of the SoC, and the only thing that says which SoC
// this is before a tree is read is MIDR. Part numbers 0x62/0x63 are the M5's
// Hidra cores (xnu cpuid.h), whose uart0 is at 0x3a5200000; everything else
// this tree knows (t8103, t8120) has it at 0x235200000. Same table as
// Sources/ARM64/AppleSoC.swift, which the Swift side uses.
#ifdef EARLY_DEBUG
.macro EARLY ch
    mrs     x9, midr_el1
    ubfx    x9, x9, #4, #12             // part number
    sub     x9, x9, #0x62
    cmp     x9, #1
    b.ls    92f                         // 0x62 or 0x63: t8142
    mov     x9, #0
    movk    x9, #0x3520, lsl #16
    movk    x9, #0x2, lsl #32           // s5l UART at 0x235200000
    b       93f
92: mov     x9, #0
    movk    x9, #0xa520, lsl #16
    movk    x9, #0x3, lsl #32           // s5l UART at 0x3a5200000 (t8142)
93: mov     x11, #0x100000              // bounded, so a dead UART cannot wedge us
90: ldr     w10, [x9, #0x10]            // UTRSTAT
    tst     w10, #2                     // TX buffer empty
    b.ne    91f
    subs    x11, x11, #1
    b.ne    90b
91: mov     w10, #\ch
    str     w10, [x9, #0x20]            // UTXH
.endm
#else
.macro EARLY ch
.endm
#endif

    .section .text.boot, "ax"
    .globl _start
    .type _start, %function
_start:
    b       _boot                       // code0
    .long   0                           // code1
    .quad   0                           // text_offset (image placed at any 2 MB boundary)
    .quad   __image_size                // image_size (incl. .bss and stack)
    .quad   IMAGE_FLAG_LE | IMAGE_FLAG_PAGE_16K | IMAGE_FLAG_ANYWHERE
    .quad   0, 0, 0                     // res2..res4
    .ascii  "ARM\x64"                   // magic
    .long   0                           // res5

// The real entry sits at image + 0x800, and the header above branches to it.
//
// Two loaders, two entry points, and only one of them asks. QEMU -kernel and
// m1n1's kboot enter at offset 0, per the Linux Image protocol, and land on
// `b _boot`. **m1n1's stage 1 does not offer the choice**: src/chainload.c is
//
//     next_stage.args[4] = new_base + 0x800;   // m1n1 entrypoint
//
// hardcoded, because m1n1 puts its 16 exception vectors (0x80 each, 0x800 in
// all) at offset 0 and its own entry is what follows them. Nothing negotiates
// this, so an image that wants to be a stage 2 — enrolled, or on the ESP —
// puts its entry there and nowhere else.
//
// The gap is why the linker script asserts on this offset rather than trusting
// the alignment: adding 0x7c0 bytes of header would silently move `_boot` to
// 0x1000 and the failure would be a machine that does nothing.
//
// It is also where a vector table goes if secondary cores are ever started:
// RVBAR points a core at a fixed address, and 0x800 of it is exactly the room
// a full table needs.
    .balign 0x800
    .globl _boot
    .type _boot, %function
_boot:
    msr     daifset, #0xf               // mask all interrupts
    EARLY   'A'

    mrs     x1, mpidr_el1
    and     x1, x1, #0xff               // Aff0 — only core 0 continues
    cbz     x1, 1f
0:  wfe
    b       0b

1:  EARLY   'B'
    mov     x19, x0                     // preserve DTB pointer

    // Apply R_AARCH64_RELATIVE fixups: *(base + r_offset) = base + r_addend.
    adrp    x20, __image_start
    add     x20, x20, :lo12:__image_start   // runtime base (link base is 0)
    adrp    x1, __rela_start
    add     x1, x1, :lo12:__rela_start
    adrp    x2, __rela_end
    add     x2, x2, :lo12:__rela_end
2:  cmp     x1, x2
    b.hs    3f
    ldp     x3, x4, [x1], #16           // r_offset, r_info
    ldr     x5, [x1], #8                // r_addend
    and     x4, x4, #0xffffffff
    cmp     x4, #1027                   // R_AARCH64_RELATIVE
    b.ne    2b
    add     x5, x5, x20
    str     x5, [x20, x3]
    b       2b

3:  EARLY   'C'
    adrp    x1, __stack_top
    add     x1, x1, :lo12:__stack_top
    mov     sp, x1

    adrp    x1, __bss_start             // zero .bss
    add     x1, x1, :lo12:__bss_start
    adrp    x2, __bss_end
    add     x2, x2, :lo12:__bss_end
4:  cmp     x1, x2
    b.hs    5f
    stp     xzr, xzr, [x1], #16
    b       4b

5:  EARLY   'D'
    dsb     sy
    ic      iallu                       // relocated code/GOT: refresh the I-cache
    dsb     sy
    isb
    EARLY   'E'
    mov     x0, x19
    bl      entry                       // Swift: @_cdecl("entry") func entry(dtb:) -> Never
6:  wfe
    b       6b
    .size _start, . - _start

// A reset vector for a secondary core, used only by the `smp` monitor command
// to read another cluster's MIDR_EL1 (the E and M cluster part
// numbers can only be read on those cores). RVBAR points a released core here;
// it runs with the MMU off, so this is PC-relative, uses no stack and never
// enters Swift. It records its MIDR into the shared slot and parks.
//
// 0x4000-aligned so the physical address satisfies RVBAR_EL2 (ADDR is [47:12]);
// the image loads on a 2 MB boundary, so a page-aligned offset stays aligned.
    .balign 0x4000
    .globl _smp_reset_stub
    .type _smp_reset_stub, %function
_smp_reset_stub:
    mrs     x0, midr_el1
    adrp    x1, _smp_midr_slot
    add     x1, x1, :lo12:_smp_midr_slot
    str     x0, [x1]
    dsb     sy
    sev
1:  wfe
    b       1b
    .size _smp_reset_stub, . - _smp_reset_stub

    .balign 8
    .globl _smp_midr_slot
_smp_midr_slot:
    .quad   0

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Minimal libc surface required by the Embedded Swift compiler output.
// Simple byte loops: correctness over speed; no self-recursion from clang
// -ffreestanding since these are hand-written.
    .text

    .globl memset
    .type memset, %function
memset:                             // (dst, int c, n) -> dst
    mov     x3, x0
    cbz     x2, 2f
1:  strb    w1, [x3], #1
    subs    x2, x2, #1
    b.ne    1b
2:  ret

    .globl memcpy
    .type memcpy, %function
memcpy:                             // (dst, src, n) -> dst
    mov     x3, x0
    cbz     x2, 2f
1:  ldrb    w4, [x1], #1
    strb    w4, [x3], #1
    subs    x2, x2, #1
    b.ne    1b
2:  ret

    .globl memmove
    .type memmove, %function
memmove:                            // (dst, src, n) -> dst
    cbz     x2, 3f
    cmp     x0, x1
    b.ls    memcpy                  // dst <= src: forward copy is safe
    add     x3, x0, x2              // backward copy
    add     x4, x1, x2
1:  ldrb    w5, [x4, #-1]!
    strb    w5, [x3, #-1]!
    subs    x2, x2, #1
    b.ne    1b
3:  ret

    .globl memcmp
    .type memcmp, %function
memcmp:
    cbz     x2, 3f
1:  ldrb    w3, [x0], #1
    ldrb    w4, [x1], #1
    subs    w3, w3, w4
    b.ne    2f
    subs    x2, x2, #1
    b.ne    1b
2:  mov     w0, w3
    ret
3:  mov     w0, #0
    ret

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The splash image, compiled in.
//
// `Framebuffer.blit` has always been able to draw premultiplied RGBA8 — what it
// never had was pixels without a serial cable to upload them through. This is
// that: `Tools/svg2raw.swift` rasterises an SVG at build time and the bytes land
// in .rodata behind a sixteen-byte header, so a boot object on the ESP carries
// its own artwork.
//
// Configured from the Makefile:
//
//     make SPLASH=~/Desktop/Daemon-phk.svg SPLASH_W=191 SPLASH_H=208
//     make SPLASH_FRAMES=~/art/jump       SPLASH_W=191 SPLASH_H=256 SPLASH_MS=100
//
// The header is width, height, frame count, frame interval in milliseconds.
// A still is one frame; `SPLASH_FRAMES` concatenates several of the same size,
// frame 0 being what `drawSplash()` paints, and `SplashAnimation` (compiled
// only with `-D SPLASH_ANIMATION`, which the Makefile sets alongside) steps
// through the rest. With neither the header is all zeros and nothing is
// emitted, which is what the `width > 0` check in Entry.swift reads. It lives
// in .rodata rather than a section of its own so `--orphan-handling=error`
// has nothing to complain about.

    .section .rodata
    .balign 4
    .globl __splash_start
__splash_start:
#if defined(SPLASH_W) && defined(SPLASH_H)
    .long   SPLASH_W
    .long   SPLASH_H
    .long   SPLASH_N
    .long   SPLASH_MS
    .incbin SPLASH_RAW
#else
    .long   0
    .long   0
    .long   0
    .long   0
#endif
    .globl __splash_end
__splash_end:

// Swift cannot take the address of a data symbol through `@_extern(c)`, so it
// asks for it the way it asks for `__image_end`: a function that returns it.
    .section .text
    .balign 4
    .globl splash_base
    .type splash_base, %function
splash_base:
    adrp    x0, __splash_start
    add     x0, x0, :lo12:__splash_start
    ret

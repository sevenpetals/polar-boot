// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// How a colour becomes a word in Apple's boot framebuffer. Pure arithmetic,
// so the host unit tests cover it — getting this wrong shows up as a photo
// of the wrong colours, which is a slow way to find a bug.
//
// The boot arguments report a depth whose low byte is bits per pixel:
//
//   30  x2r10g10b10 — red at 29:20, green 19:10, blue 9:0, top two bits zero
//   32  x8r8g8b8    — the ordinary byte layout
//
// Only the top eight bits of each 10-bit channel are filled, matching m1n1,
// so white comes out as 0x3fcff3fc rather than all ones.

enum FramebufferFormat {
    static func bitsPerPixel(_ depth: UInt64) -> UInt64 { depth & 0xff }
    static func isHiDPI(_ depth: UInt64) -> Bool { depth & (1 << 16) != 0 }

    static func pack(red: UInt8, green: UInt8, blue: UInt8, depth: UInt64) -> UInt32 {
        if bitsPerPixel(depth) == 32 {
            return UInt32(blue) | UInt32(green) << 8 | UInt32(red) << 16
        }
        return UInt32(blue) << 2 | UInt32(green) << 12 | UInt32(red) << 22
    }

    static func unpack(_ word: UInt32, depth: UInt64) -> (red: UInt8, green: UInt8, blue: UInt8) {
        if bitsPerPixel(depth) == 32 {
            return (UInt8(truncatingIfNeeded: word >> 16),
                    UInt8(truncatingIfNeeded: word >> 8),
                    UInt8(truncatingIfNeeded: word))
        }
        return (UInt8(truncatingIfNeeded: word >> 22),
                UInt8(truncatingIfNeeded: word >> 12),
                UInt8(truncatingIfNeeded: word >> 2))
    }

    /// 0xRRGGBB as people write it.
    static func pack(rgb: UInt32, depth: UInt64) -> UInt32 {
        pack(red: UInt8(truncatingIfNeeded: rgb >> 16),
             green: UInt8(truncatingIfNeeded: rgb >> 8),
             blue: UInt8(truncatingIfNeeded: rgb), depth: depth)
    }

    /// Source-over with a premultiplied source, which is the only kind Core
    /// Graphics hands out: out = src + dst * (255 - a) / 255.
    static func over(sourceRed: UInt8, sourceGreen: UInt8, sourceBlue: UInt8, alpha: UInt8,
                     destinationRed: UInt8, destinationGreen: UInt8, destinationBlue: UInt8)
        -> (red: UInt8, green: UInt8, blue: UInt8) {
        let inverse = UInt32(255 - alpha)
        func mix(_ source: UInt8, _ destination: UInt8) -> UInt8 {
            let v = UInt32(source) + (UInt32(destination) * inverse + 127) / 255
            return UInt8(truncatingIfNeeded: v > 255 ? 255 : v)
        }
        return (mix(sourceRed, destinationRed),
                mix(sourceGreen, destinationGreen),
                mix(sourceBlue, destinationBlue))
    }
}

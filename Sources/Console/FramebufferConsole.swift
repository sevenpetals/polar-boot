// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// A text console on a scanout surface: 32-bit BGRA, the format the DCP paths
// allocate (DCPHDMILight.allocateOwnSurface). Console.putByte mirrors every
// byte here once a display path has attached a lit surface, so the monitor
// shows what the serial line shows — the end-user console that needs no
// debug cable. Pure: the cache clean the DCP needs (it reads DRAM, not our cache)
// comes in as `flush`, so the host tests draw into an array.

enum FramebufferConsole {
    /// Clean `bytes` at `address` to the point the display engine reads.
    typealias Flush = (_ address: UInt64, _ bytes: Int) -> Void

    nonisolated(unsafe) private static var pixels: UnsafeMutablePointer<UInt32>? = nil
    nonisolated(unsafe) private static var flush: Flush? = nil
    nonisolated(unsafe) private static var width = 0, height = 0, stride = 0   // stride in pixels
    nonisolated(unsafe) private static var cellW = 8, cellH = 16
    nonisolated(unsafe) private static var cols = 0, rows = 0, cx = 0, cy = 0
    nonisolated(unsafe) static var foreground: UInt32 = 0xffd8_d8d8
    nonisolated(unsafe) static var background: UInt32 = 0xff00_0000

    static var active: Bool { pixels != nil }
    static var columns: Int { cols }
    static var lines: Int { rows }
    static var cursor: (column: Int, line: Int) { (cx, cy) }

    /// Take over `width` x `height` pixels at `address` (`strideBytes` per
    /// line), clear them and start at the top left. The cell is the one that
    /// gives about 120 columns: 32x64 from 3200 across (4K: 120x33), 16x32
    /// from 1600 (1080p: 120x33), 8x16 below — legible at a desk on each.
    static func attach(address: UInt64, width w: Int, height h: Int, strideBytes: Int, flush f: Flush?) {
        guard w >= 8, h >= 16, strideBytes >= w * 4,
              let p = UnsafeMutablePointer<UInt32>(bitPattern: UInt(address)) else { return }
        pixels = p; flush = f
        width = w; height = h; stride = strideBytes / 4
        (cellW, cellH) = w >= 3200 ? (32, 64) : w >= 1600 ? (16, 32) : (8, 16)
        cols = w / cellW; rows = h / cellH
        cx = 0; cy = 0
        clear()
    }

    static func detach() { pixels = nil; flush = nil }

    static func clear() {
        guard let p = pixels else { return }
        for y in 0..<height {
            let line = p + y * stride
            for x in 0..<width { line[x] = background }
        }
        flushLines(0, height)
        cx = 0; cy = 0
    }

    static func putByte(_ b: UInt8) {
        guard pixels != nil else { return }
        switch b {
        case 0x0a: newline()
        case 0x0d: cx = 0
        case 0x08: if cx > 0 { cx -= 1; draw(0x20, at: cx, cy) }
        case 0x09:
            let next = (cx + 8) & ~7
            while cx < next && cx < cols { draw(0x20, at: cx, cy); cx += 1 }
            if cx >= cols { newline() }
        default:
            if b < 0x20 { return }                      // other controls: nothing to show
            if cx >= cols { newline() }
            draw(b, at: cx, cy)
            cx += 1
        }
    }

    private static func newline() {
        cx = 0
        cy += 1
        if cy >= rows { scroll(by: max(1, rows / 4)) }
    }

    /// Jump scroll: a quarter of the screen at a time, so a burst of log lines
    /// costs a few moves of the whole surface instead of one per line.
    private static func scroll(by n: Int) {
        guard let p = pixels else { return }
        let keep = (rows - n) * cellH
        let moved = n * cellH
        for y in 0..<keep {
            UnsafeMutableRawPointer(p + y * stride)
                .copyMemory(from: UnsafeRawPointer(p + (y + moved) * stride), byteCount: width * 4)
        }
        for y in keep..<(rows * cellH) {
            let line = p + y * stride
            for x in 0..<width { line[x] = background }
        }
        flushLines(0, rows * cellH)
        cy = rows - n
    }

    private static func draw(_ c: UInt8, at col: Int, _ row: Int) {
        guard let p = pixels else { return }
        let ch = c >= FontData.first && c <= FontData.last ? c : UInt8(ascii: "?")
        let g = Int(ch - FontData.first) * cellH
        let x0 = col * cellW, y0 = row * cellH
        for y in 0..<cellH {
            let bits: UInt32
            switch cellW {
            case 32: bits = FontData.glyphs32x64[g + y]
            case 16: bits = UInt32(FontData.glyphs16x32[g + y])
            default: bits = UInt32(FontData.glyphs8x16[g + y])
            }
            let line = p + (y0 + y) * stride + x0
            for x in 0..<cellW {
                line[x] = bits & (1 << UInt32(cellW - 1 - x)) != 0 ? foreground : background
            }
            flush?(UInt64(UInt(bitPattern: line)), cellW * 4)
        }
    }

    private static func flushLines(_ y0: Int, _ y1: Int) {
        guard let p = pixels, let f = flush else { return }
        for y in y0..<y1 { f(UInt64(UInt(bitPattern: p + y * stride)), width * 4) }
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The framebuffer iBoot left running. The display controller keeps scanning
// it out long after the boot loader hands over — m1n1's own shutdown never
// touches the display — so putting pixels on the panel needs nothing but
// this memory and the geometry the boot arguments carry.

import _Volatile

struct Framebuffer {
    let base: UInt
    let width: Int
    let height: Int
    /// Bytes per row, as the boot arguments report it.
    let strideBytes: Int
    let depth: UInt64

    var pixelStride: Int { strideBytes / 4 }
    var sizeBytes: UInt64 { UInt64(strideBytes * height) }

    nonisolated(unsafe) static var current: Framebuffer? = nil

    static func discover() -> Framebuffer? {
        if let args = Platform.bootArgs, args.videoBase != 0,
           args.videoWidth > 0, args.videoHeight > 0, args.videoStride >= args.videoWidth * 4 {
            return Framebuffer(base: UInt(args.videoBase), width: Int(args.videoWidth),
                               height: Int(args.videoHeight), strideBytes: Int(args.videoStride),
                               depth: args.videoDepth)
        }
        // Booted as someone else's payload: the panel is wherever the device
        // tree says it is. This is the other half of what `boot` writes.
        if let fdt = Platform.dtb, let panel = FDTFramebuffer.read(fdt) {
            return Framebuffer(base: UInt(panel.base), width: panel.width, height: panel.height,
                               strideBytes: panel.strideBytes, depth: panel.depth)
        }
        return nil
    }

    /// Map it so writes actually reach the panel, and keep the allocator off
    /// it. The display controller does not snoop our caches, so the range
    /// goes in as normal non-cacheable — the same thing m1n1 does, and
    /// cheaper than cleaning after every draw.
    @discardableResult
    func prepare() -> Bool {
        PageAllocator.reserve(PhysicalAddress(UInt64(base)), size: sizeBytes)
        guard MMU.isEnabled, let table = MMU.kernelTable else { return true }
        let start = PhysicalAddress(UInt64(base)).alignedDown(to: Granule16K.pageSize)
        let end = (PhysicalAddress(UInt64(base)) + sizeBytes).alignedUp(to: Granule16K.pageSize)
        let ok = table.map(start.identityVirtual, to: start, size: end - start, .normalNC)
        CPU.TLB.invalidateCurrentEL()
        return ok
    }

    private func word(_ x: Int, _ y: Int) -> VolatileMappedRegister<UInt32> {
        .init(unsafeBitPattern: base + UInt(y * strideBytes + x * 4))
    }

    func pixel(x: Int, y: Int) -> UInt32 {
        guard x >= 0, y >= 0, x < width, y < height else { return 0 }
        return word(x, y).load()
    }

    func setPixel(x: Int, y: Int, _ value: UInt32) {
        guard x >= 0, y >= 0, x < width, y < height else { return }
        word(x, y).store(value)
    }

    func fill(x: Int, y: Int, width w: Int, height h: Int, rgb: UInt32) {
        let value = FramebufferFormat.pack(rgb: rgb, depth: depth)
        for row in max(0, y)..<min(height, y + h) {
            for column in max(0, x)..<min(width, x + w) {
                word(column, row).store(value)
            }
        }
    }

    func clear(rgb: UInt32) { fill(x: 0, y: 0, width: width, height: height, rgb: rgb) }

    /// Draw premultiplied RGBA8 over what is already there. Bytes are in the
    /// order red, green, blue, alpha — the same layout m1n1's logo blobs use.
    ///
    /// With `background` the image is composited over that colour instead and
    /// every pixel of the rectangle is written, transparent ones included: one
    /// pass, nothing read back from the panel, and whatever was there before
    /// is gone — which is what a frame that replaces the previous one wants.
    func blit(image: UInt64, imageWidth: Int, imageHeight: Int, x: Int, y: Int,
              background: UInt32? = nil) {
        guard let bytes = UnsafePointer<UInt8>(bitPattern: UInt(image)) else { return }
        let ground = background.map { (red: UInt8($0 >> 16 & 0xff), green: UInt8($0 >> 8 & 0xff), blue: UInt8($0 & 0xff)) }
        for row in 0..<imageHeight {
            let destinationY = y + row
            if destinationY < 0 || destinationY >= height { continue }
            for column in 0..<imageWidth {
                let destinationX = x + column
                if destinationX < 0 || destinationX >= width { continue }
                let i = (row * imageWidth + column) * 4
                let alpha = bytes[i + 3]
                let colour: (red: UInt8, green: UInt8, blue: UInt8)
                if alpha == 255 {
                    colour = (bytes[i], bytes[i + 1], bytes[i + 2])
                } else if alpha == 0 {
                    guard let ground else { continue }
                    colour = ground
                } else {
                    let under = ground ?? FramebufferFormat.unpack(word(destinationX, destinationY).load(), depth: depth)
                    colour = FramebufferFormat.over(sourceRed: bytes[i], sourceGreen: bytes[i + 1],
                                                    sourceBlue: bytes[i + 2], alpha: alpha,
                                                    destinationRed: under.red,
                                                    destinationGreen: under.green,
                                                    destinationBlue: under.blue)
                }
                word(destinationX, destinationY).store(
                    FramebufferFormat.pack(red: colour.red, green: colour.green, blue: colour.blue, depth: depth))
            }
        }
    }

    /// Bars of known colours: a photograph of these says whether the channel
    /// order and bit positions are right.
    func drawTestPattern() {
        let colours: [UInt32] = [0xff0000, 0x00ff00, 0x0000ff, 0xffffff,
                                 0xffff00, 0x00ffff, 0xff00ff, 0x808080]
        let barWidth = 80, barHeight = 120
        let left = (width - barWidth * colours.count) / 2
        let top = height / 8
        for (index, colour) in colours.enumerated() {
            fill(x: left + index * barWidth, y: top, width: barWidth, height: barHeight, rgb: colour)
        }
    }

    func describe() {
        Console.write("  base    "); Console.writeHex(UInt64(base), digits: 10); Console.putByte(0x0a)
        Console.write("  size    "); Console.writeDecimal(UInt64(width))
        Console.write(" x "); Console.writeDecimal(UInt64(height))
        Console.write(", stride "); Console.writeDecimal(UInt64(strideBytes)); Console.writeLine(" bytes")
        Console.write("  depth   "); Console.writeHex(depth, digits: 6)
        Console.write("  "); Console.writeDecimal(FramebufferFormat.bitsPerPixel(depth))
        Console.write(" bpp, ")
        Console.write(FramebufferFormat.bitsPerPixel(depth) == 32 ? "x8r8g8b8" : "x2r10g10b10")
        Console.writeLine(FramebufferFormat.isHiDPI(depth) ? ", hidpi" : "")
    }
}

// The compiled-in splash. `Assembly/splash.S` puts a sixteen-byte header —
// width, height, frame count, milliseconds per frame — and the frames in
// .rodata; with no `SPLASH=` at build time the header is all zeros and there
// is nothing to draw.
@_extern(c, "splash_base") func splashBase() -> UInt64

struct SplashHeader {
    static let size: UInt64 = 16
    let base: UInt64
    let width: Int
    let height: Int
    let frames: Int
    let milliseconds: UInt64

    static func read() -> SplashHeader? {
        let base = splashBase()
        guard let p = UnsafeRawPointer(bitPattern: UInt(base)) else { return nil }
        let w = Int(p.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
        let h = Int(p.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
        let n = Int(p.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
        let ms = UInt64(p.loadUnaligned(fromByteOffset: 12, as: UInt32.self))
        guard w > 0, h > 0, n > 0 else { return nil }
        return SplashHeader(base: base, width: w, height: h, frames: n, milliseconds: ms)
    }

    var frameBytes: UInt64 { UInt64(width * height * 4) }
    func frame(_ index: Int) -> UInt64 { base + SplashHeader.size + UInt64(index) * frameBytes }
}

extension Framebuffer {
    /// Draw the built-in splash (its first frame), centred. False when the
    /// image was not built in, so the caller can fall back to something.
    @discardableResult
    func drawSplash() -> Bool {
        guard let splash = SplashHeader.read(),
              splash.width <= width, splash.height <= height else { return false }
        blit(image: splash.frame(0), imageWidth: splash.width, imageHeight: splash.height,
             x: (width - splash.width) / 2, y: (height - splash.height) / 2)
        return true
    }
}

#if SPLASH_ANIMATION
/// The splash's other frames, stepped while the boot goes on.
///
/// There is one core and no scheduler, so nothing here runs on its own:
/// `tick()` is called from `Console.putByte`, which is the one thing every
/// stage of the boot does continuously, and advances a frame when enough time
/// has passed. A daemon that stops moving therefore means the boot is stuck
/// somewhere that prints nothing — the same signal the serial log gives, on
/// the panel, for a machine with no probe attached.
///
/// Compiled only into the `SPLASH_FRAMES=` variant, so the images the test
/// suite runs — and everything m1n1 chainloads — carry none of this.
enum SplashAnimation {
    nonisolated(unsafe) private static var splash: SplashHeader? = nil
    nonisolated(unsafe) private static var interval: UInt64 = 0
    nonisolated(unsafe) private static var frame = 0
    nonisolated(unsafe) private static var lastAt: UInt64 = 0
    nonisolated(unsafe) private static var x = 0
    nonisolated(unsafe) private static var y = 0
    nonisolated(unsafe) private static var background: UInt32 = 0
    nonisolated(unsafe) private static var mapped = false
    /// Set across a blit so a fault inside it, whose dump also prints,
    /// cannot re-enter the blit that faulted.
    nonisolated(unsafe) private static var drawing = false

    /// Frame 0 is on the panel already, centred; the rest go in its place.
    static func start(on panel: Framebuffer, background colour: UInt32) {
        guard let header = SplashHeader.read(), header.frames > 1,
              header.width <= panel.width, header.height <= panel.height else { return }
        splash = header
        interval = Timer.ticks(milliseconds: header.milliseconds)
        x = (panel.width - header.width) / 2
        y = (panel.height - header.height) / 2
        background = colour
        frame = 0
        lastAt = Timer.now
        mapped = !MMU.isEnabled ? false : panel.prepare()
    }

    /// The last frame drawn stays; the panel belongs to someone else now.
    static func stop() { splash = nil }

    static func tick() {
        guard let header = splash, !drawing, let panel = Framebuffer.current else { return }
        // The first frame was painted at the physical address with the MMU
        // off. Once it is on, the panel has to be mapped — non-cacheable, so
        // the display controller sees the stores — before the next one.
        if !mapped && MMU.isEnabled {
            drawing = true
            mapped = panel.prepare()
            drawing = false
            if !mapped { splash = nil; return }
        }
        let now = Timer.now
        guard now &- lastAt >= interval else { return }
        lastAt = now
        frame += 1
        if frame == header.frames { frame = 0 }
        drawing = true
        panel.blit(image: header.frame(frame), imageWidth: header.width, imageHeight: header.height,
                   x: x, y: y, background: background)
        drawing = false
    }
}
#endif

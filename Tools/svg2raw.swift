// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Rasterise an image (SVG included) to headerless RGBA8 — byte order R, G,
// B, A — the same shape m1n1's own logo blobs use, and what the monitor's
// `fb image` expects. AppKit reads SVG, so this needs nothing installed.
//
//   swift Tools/svg2raw.swift in.svg out.raw [width height]

import AppKit
import Foundation

// Drawing needs an application object even with no window on screen.
_ = NSApplication.shared

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8) ?? Data())
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count >= 3 else {
    FileHandle.standardError.write("usage: svg2raw <in> <out.raw> [width height]\n".data(using: .utf8) ?? Data())
    exit(2)
}
let inputPath = arguments[1], outputPath = arguments[2]

guard let image = NSImage(contentsOfFile: inputPath) else { fail("cannot read \(inputPath)") }
var width = Int(image.size.width.rounded())
var height = Int(image.size.height.rounded())
if arguments.count >= 5 {
    guard let w = Int(arguments[3]), let h = Int(arguments[4]) else { fail("width and height must be numbers") }
    width = w
    height = h
}
guard width > 0, height > 0 else { fail("the image reports no size; pass width and height") }

// Premultiplied alpha, which is the only kind Core Graphics will draw into.
// The device composites accordingly: out = src + dst * (255 - a) / 255.
guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                 isPlanar: false, colorSpaceName: .deviceRGB,
                                 bitmapFormat: [],
                                 bytesPerRow: width * 4, bitsPerPixel: 32) else { fail("cannot make a bitmap") }
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSGraphicsContext.current?.imageInterpolation = .high
NSColor.clear.set()
NSRect(x: 0, y: 0, width: width, height: height).fill(using: .copy)
image.draw(in: NSRect(x: 0, y: 0, width: width, height: height),
           from: .zero, operation: .sourceOver, fraction: 1.0)
NSGraphicsContext.restoreGraphicsState()

guard let pixels = rep.bitmapData else { fail("no pixels came back") }
// Drawing uses a bottom-left origin, but the rep already stores its rows
// top-down, the way a framebuffer wants them. Flipping here turns the
// picture upside down; just copy the rows through, honouring the stride.
var out = Data(count: width * height * 4)
out.withUnsafeMutableBytes { raw in
    let dst = raw.bindMemory(to: UInt8.self).baseAddress!
    for row in 0..<height {
        (dst + row * width * 4).update(from: pixels + row * rep.bytesPerRow, count: width * 4)
    }
}
do { try out.write(to: URL(fileURLWithPath: outputPath)) } catch { fail("cannot write \(outputPath): \(error)") }
var opaque = 0
out.withUnsafeBytes { raw in
    for i in stride(from: 3, to: raw.count, by: 4) where raw[i] > 0 { opaque += 1 }
}
print("\(outputPath): \(width)x\(height) premultiplied RGBA8, \(out.count) bytes, \(opaque) pixels with coverage")

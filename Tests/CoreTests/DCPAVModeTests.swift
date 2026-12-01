// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// A minimal writer for the binary OSSerialize format, so the tests can build
/// the TimingElements / ColorElements blobs the DCP would send and check both
/// the reader (OSSerialize) and the mode pick (DCPAVMode). The reader drives iteration off the element
/// counts, so the "last in collection" bit is left unset here.
private struct OSSWriter {
    var bytes: [UInt8] = []
    init() { putU32(0x0000_00d3) }                 // signature

    mutating func putU32(_ v: UInt32) { for i in 0..<4 { bytes.append(UInt8(truncatingIfNeeded: v >> (i * 8))) } }
    mutating func putU64(_ v: UInt64) { for i in 0..<8 { bytes.append(UInt8(truncatingIfNeeded: v >> (i * 8))) } }
    mutating func align() { while bytes.count % 4 != 0 { bytes.append(0) } }
    mutating func tag(_ type: UInt8, _ len: UInt32) { align(); putU32(UInt32(type) << 24 | (len & 0xff_ffff)) }

    mutating func number(_ v: UInt64) { tag(0x04, 0); putU64(v) }
    mutating func bool(_ v: Bool) { tag(0x0b, v ? 1 : 0) }
    mutating func string(_ s: String) {
        let u = Array(s.utf8); tag(0x09, UInt32(u.count)); bytes.append(contentsOf: u)
    }
    mutating func dictHeader(_ pairs: Int) { tag(0x01, UInt32(pairs)) }
    mutating func arrayHeader(_ count: Int) { tag(0x02, UInt32(count)) }
}

/// Build a colour dict (ColorModes / ColorElements entry).
private func colorDict(_ w: inout OSSWriter, id: UInt64, depth: UInt64, encoding: UInt64,
                       colorimetry: UInt64, dynamicRange: UInt64, score: UInt64,
                       isVirtual: Bool = false, downstreamFormat: Bool = false) {
    var pairs = 7 + (isVirtual ? 1 : 0) + (downstreamFormat ? 1 : 0)
    w.dictHeader(pairs)
    w.string("ID"); w.number(id)
    w.string("Depth"); w.number(depth)
    w.string("PixelEncoding"); w.number(encoding)
    w.string("Colorimetry"); w.number(colorimetry)
    w.string("DynamicRange"); w.number(dynamicRange)
    w.string("Score"); w.number(score)
    w.string("Pad"); w.number(0)
    if isVirtual { w.string("IsVirtual"); w.bool(true) }
    if downstreamFormat { w.string("DownstreamFormat"); w.number(1) }
    _ = pairs
}

/// Build a timing dict with embedded ColorModes.
private func timingDict(_ w: inout OSSWriter, id: UInt64, width: UInt64, height: UInt64,
                        hz: UInt64, score: UInt64, isVirtual: Bool,
                        colors: [(id: UInt64, depth: UInt64, enc: UInt64, col: UInt64, dyn: UInt64, score: UInt64)]) {
    w.dictHeader(6)
    w.string("ID"); w.number(id)
    w.string("Score"); w.number(score)
    w.string("IsVirtual"); w.bool(isVirtual)
    w.string("HorizontalAttributes")
    w.dictHeader(1); w.string("Active"); w.number(width)
    w.string("VerticalAttributes")
    w.dictHeader(2); w.string("Active"); w.number(height); w.string("SyncRate"); w.number(hz << 16)
    w.string("ColorModes")
    w.arrayHeader(colors.count)
    for c in colors {
        colorDict(&w, id: c.id, depth: c.depth, encoding: c.enc, colorimetry: c.col,
                  dynamicRange: c.dyn, score: c.score)
    }
}

final class OSSerializeTests: XCTestCase {
    func testParseNumbersStringsDictArray() {
        var w = OSSWriter()
        w.dictHeader(2)
        w.string("A"); w.number(0x1122_3344_5566_7788)
        w.string("List"); w.arrayHeader(3)
        w.number(10); w.number(20); w.number(30)
        w.bytes.withUnsafeBytes {
            guard let o = OSSerialize.parse($0) else { return XCTFail("parse") }
            XCTAssertEqual(o.num(o.root, "A"), 0x1122_3344_5566_7788)
            let list = o.get(o.root, "List")
            XCTAssertGreaterThanOrEqual(list, 0)
            var sum: UInt64 = 0
            var e = o.first(list)
            while e >= 0 { sum += o.num(e); e = o.next(e) }
            XCTAssertEqual(sum, 60)
            XCTAssertEqual(o.get(o.root, "Missing"), -1)
        }
    }

    func testRejectsBadSignature() {
        var bytes: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0]
        bytes.withUnsafeBytes { XCTAssertNil(OSSerialize.parse($0)) }
    }
}

final class DCPAVModeTests: XCTestCase {
    /// Two timings; the later equal-Score one wins the tie (89 over 88), and
    /// the clean colour (ID 3) is chosen over the green one (117) from the
    /// global ColorElements by lowest ID — exactly what lit the M6.
    func testMS2109LikePick() {
        // TimingElements: 88 and 89, both 1280x720@60, equal Score; each
        // offers only the tinted colours in ColorModes.
        var timings = OSSWriter()
        timings.arrayHeader(2)
        let modeColors: [(UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)] = [
            (117, 8, 3, 1, 1, 100), (112, 8, 0, 10, 0, 90),
        ]
        timingDict(&timings, id: 88, width: 1280, height: 720, hz: 60, score: 0x1000, isVirtual: false,
                   colors: modeColors.map { (id: $0.0, depth: $0.1, enc: $0.2, col: $0.3, dyn: $0.4, score: $0.5) })
        timingDict(&timings, id: 89, width: 1280, height: 720, hz: 60, score: 0x1000, isVirtual: false,
                   colors: modeColors.map { (id: $0.0, depth: $0.1, enc: $0.2, col: $0.3, dyn: $0.4, score: $0.5) })

        // Global ColorElements: 3 (clean), 117 (green, has DownstreamFormat),
        // 112 (black). Only 3 and 117 are 8-bit/enc3/colorimetry1/limited;
        // 117 is excluded by its DownstreamFormat, so 3 wins.
        var colors = OSSWriter()
        colors.arrayHeader(3)
        colorDict(&colors, id: 117, depth: 8, encoding: 3, colorimetry: 1, dynamicRange: 1, score: 50,
                  downstreamFormat: true)
        colorDict(&colors, id: 3, depth: 8, encoding: 3, colorimetry: 1, dynamicRange: 1, score: 10)
        colorDict(&colors, id: 112, depth: 8, encoding: 0, colorimetry: 10, dynamicRange: 0, score: 99)

        timings.bytes.withUnsafeBytes { t in
            colors.bytes.withUnsafeBytes { c in
                guard let m = DCPAVMode.pick(preferred: nil, timings: t, colors: c) else {
                    return XCTFail("pick returned nil")
                }
                XCTAssertEqual(m.timing, 89)       // later tie wins
                XCTAssertEqual(m.width, 1280)
                XCTAssertEqual(m.height, 720)
                XCTAssertEqual(m.hz, 60)
                XCTAssertEqual(m.color, 3)         // global ColorElements, lowest clean ID
            }
        }
    }

    /// A preferred entry beats a higher-Score plain one, and virtual/oversize
    /// timings are skipped.
    func testPreferredBeatsPlainAndSkipsVirtual() {
        let clean: [(UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)] = [(3, 8, 3, 1, 1, 10)]
        func mk(_ id: UInt64, _ w: UInt64, _ h: UInt64, _ score: UInt64, virtual: Bool) -> [(id: UInt64, depth: UInt64, enc: UInt64, col: UInt64, dyn: UInt64, score: UInt64)] {
            clean.map { (id: $0.0, depth: $0.1, enc: $0.2, col: $0.3, dyn: $0.4, score: $0.5) }
        }
        var preferred = OSSWriter()
        preferred.arrayHeader(1)
        timingDict(&preferred, id: 50, width: 1920, height: 1080, hz: 60, score: 0x10, isVirtual: false, colors: mk(3, 0, 0, 0, virtual: false))

        var timings = OSSWriter()
        timings.arrayHeader(2)
        // A huge Score plain entry, and a virtual one that must be skipped.
        timingDict(&timings, id: 60, width: 3840, height: 2160, hz: 60, score: 0xffff, isVirtual: false, colors: mk(3, 0, 0, 0, virtual: false))
        timingDict(&timings, id: 61, width: 1280, height: 720, hz: 60, score: 0xffff, isVirtual: true, colors: mk(3, 0, 0, 0, virtual: false))

        preferred.bytes.withUnsafeBytes { p in
            timings.bytes.withUnsafeBytes { t in
                // No max cap: the preferred entry still wins over the bigger plain one.
                guard let m = DCPAVMode.pick(preferred: p, timings: t, colors: nil) else {
                    return XCTFail("nil")
                }
                XCTAssertEqual(m.timing, 50)
            }
        }
    }

    func testMaxCapAndOverrides() {
        let clean = [(id: UInt64(3), depth: UInt64(8), enc: UInt64(3), col: UInt64(1), dyn: UInt64(1), score: UInt64(10))]
        var timings = OSSWriter()
        timings.arrayHeader(2)
        timingDict(&timings, id: 70, width: 3840, height: 2160, hz: 60, score: 0x20, isVirtual: false, colors: clean)
        timingDict(&timings, id: 71, width: 1280, height: 720, hz: 60, score: 0x10, isVirtual: false, colors: clean)

        timings.bytes.withUnsafeBytes { t in
            // Cap below 4K: only 1280x720 fits.
            guard let m = DCPAVMode.pick(preferred: nil, timings: t, colors: nil,
                                         maxWidth: 1920, maxHeight: 1080) else { return XCTFail("nil") }
            XCTAssertEqual(m.timing, 71)
            // Overrides force the choice regardless.
            guard let m2 = DCPAVMode.pick(preferred: nil, timings: t, colors: nil,
                                          timingOverride: 70, colorOverride: 9) else { return XCTFail("nil") }
            XCTAssertEqual(m2.timing, 70)
            XCTAssertEqual(m2.color, 9)
        }
    }

    func testNoFittingModeReturnsNil() {
        let clean = [(id: UInt64(3), depth: UInt64(8), enc: UInt64(3), col: UInt64(1), dyn: UInt64(1), score: UInt64(10))]
        var timings = OSSWriter()
        timings.arrayHeader(1)
        timingDict(&timings, id: 80, width: 5120, height: 2880, hz: 60, score: 0x10, isVirtual: false, colors: clean)
        timings.bytes.withUnsafeBytes { t in
            XCTAssertNil(DCPAVMode.pick(preferred: nil, timings: t, colors: nil,
                                        maxWidth: 1920, maxHeight: 1080))
        }
    }
}

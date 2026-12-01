// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// The whole /chosen/framebuffer edit, run the way the loader runs it: one
/// `FDTEditor.rebuild` per property, ping-ponging between two buffers.
final class FDTFramebufferTests: XCTestCase {
    /// / { #address-cells = <2>; #size-cells = <2>; chosen { bootargs = "old"; }; }
    private func makeDTB(chosenCells: (UInt32, UInt32)? = nil) -> [UInt8] {
        var s: [UInt8] = []
        func be32(_ v: UInt32) { s += [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
        func name(_ n: String) { s += Array(n.utf8) + [0]; while s.count % 4 != 0 { s.append(0) } }
        // strings: "#address-cells\0#size-cells\0bootargs\0"
        let addressOff: UInt32 = 0, sizeOff: UInt32 = 15, bootargsOff: UInt32 = 15 + 12
        var strings: [UInt8] = []
        for word in ["#address-cells", "#size-cells", "bootargs"] { strings += Array(word.utf8); strings.append(0) }
        func cells(_ a: UInt32, _ z: UInt32) {
            be32(3); be32(4); be32(addressOff); be32(a)
            be32(3); be32(4); be32(sizeOff); be32(z)
        }
        be32(1); name("")
        cells(2, 2)
        be32(1); name("chosen")
        if let c = chosenCells { cells(c.0, c.1) }
        be32(3); be32(4); be32(bootargsOff); s += Array("old".utf8) + [0]
        be32(2)
        be32(2)
        be32(9)
        let structBlock = s
        s = []
        let rsv = [UInt8](repeating: 0, count: 16)
        let structOff = 40 + rsv.count
        let stringsOff = structOff + structBlock.count
        be32(0xd00dfeed); be32(UInt32(stringsOff + strings.count)); be32(UInt32(structOff)); be32(UInt32(stringsOff))
        be32(40); be32(17); be32(16); be32(0); be32(UInt32(strings.count)); be32(UInt32(structBlock.count))
        return s + rsv + structBlock + strings
    }

    /// Run FDTFramebuffer.describe over `src`, returning the rebuilt tree.
    /// The same call the loader makes, on the same builder.
    private func describe(_ src: [UInt8], base: UInt64, width: Int, height: Int,
                          stride: Int, depth: UInt64) -> [UInt8]? {
        let capacity = src.count + 4096
        var out = [UInt8](repeating: 0, count: capacity)
        var written: Int? = nil
        src.withUnsafeBufferPointer { source in
            let fdt = FDT(at: UInt64(UInt(bitPattern: source.baseAddress!)))!
            out.withUnsafeMutableBytes { raw in
                guard var builder = FDTBuilder.open(fdt, into: raw.baseAddress!, capacity: capacity)
                else { return }
                guard FDTFramebuffer.describe(&builder, base: base, width: width, height: height,
                                              strideBytes: stride, depth: depth) else { return }
                XCTAssertNil(builder.view.validate())
                written = builder.finish()
            }
        }
        guard let w = written else { return nil }
        return Array(out[0..<w])
    }

    private func withFDT<T>(_ bytes: [UInt8], _ body: (FDT) -> T) -> T {
        bytes.withUnsafeBufferPointer { body(FDT(at: UInt64(UInt(bitPattern: $0.baseAddress!)))!) }
    }

    func testWritesTheWholeNode() {
        // an M1 Air panel: 2560x1600 at 30 bpp, 10240 bytes a row
        guard let out = describe(makeDTB(), base: 0x9_e000_0000, width: 2560, height: 1600,
                                 stride: 10240, depth: 30) else { return XCTFail("describe") }
        withFDT(out) { fdt in
            XCTAssertEqual(fdt.totalSize, out.count)
            let fb = fdt.node(atPath: "/chosen/framebuffer")!
            XCTAssertTrue(fdt.property(fb, "compatible")!.containsString("simple-framebuffer"))
            let reg = fdt.property(fb, "reg")!
            XCTAssertEqual(reg.length, 16)               // two cells each, from the root
            XCTAssertEqual(reg.cells(2, at: 0), 0x9_e000_0000)
            XCTAssertEqual(reg.cells(2, at: 2), UInt64(10240 * 1600))
            XCTAssertEqual(fdt.property(fb, "width")!.u32, 2560)
            XCTAssertEqual(fdt.property(fb, "height")!.u32, 1600)
            XCTAssertEqual(fdt.property(fb, "stride")!.u32, 10240)
            XCTAssertEqual(String(decoding: fdt.property(fb, "format")!.string, as: UTF8.self), "x2r10g10b10")
            XCTAssertEqual(String(decoding: fdt.property(fb, "status")!.string, as: UTF8.self), "okay")
            // the scanout memory is reserved, exactly once
            var entries: [(UInt64, UInt64)] = []
            fdt.forEachReservation { entries.append(($0, $1)) }
            XCTAssertEqual(entries.count, 1)
            XCTAssertEqual(entries.first?.0, 0x9_e000_0000)
            XCTAssertEqual(entries.first?.1, UInt64(10240 * 1600))
            // and /chosen still says what it said
            XCTAssertEqual(String(decoding: fdt.property(fdt.node(atPath: "/chosen")!, "bootargs")!.string,
                                  as: UTF8.self), "old")
        }
    }

    func test32BitPanelGetsTheOtherFormat() {
        guard let out = describe(makeDTB(), base: 0x8000_0000, width: 640, height: 480,
                                 stride: 2560, depth: 32) else { return XCTFail("describe") }
        withFDT(out) { fdt in
            let fb = fdt.node(atPath: "/chosen/framebuffer")!
            XCTAssertEqual(String(decoding: fdt.property(fb, "format")!.string, as: UTF8.self), "x8r8g8b8")
        }
    }

    func testChosenOwnCellsWin() {
        guard let out = describe(makeDTB(chosenCells: (1, 1)), base: 0x8000_0000, width: 640, height: 480,
                                 stride: 2560, depth: 32) else { return XCTFail("describe") }
        withFDT(out) { fdt in
            let reg = fdt.property(fdt.node(atPath: "/chosen/framebuffer")!, "reg")!
            XCTAssertEqual(reg.length, 8)
            XCTAssertEqual(reg.cells(1, at: 0), 0x8000_0000)
            XCTAssertEqual(reg.cells(1, at: 1), UInt64(2560 * 480))
        }
    }

    /// Apple's tree ships /chosen/framebuffer disabled with a zero reg, the
    /// way m1n1 hands it over; filling it in has to enable it too.
    func testEnablesAPlaceholderNode() {
        var dtb = rebuild(makeDTB(), node: "/chosen/framebuffer", name: "status",
                          value: Array("disabled".utf8) + [0])!
        dtb = rebuild(dtb, node: "/chosen/framebuffer", name: "reg", value: [UInt8](repeating: 0, count: 16))!
        let out = describe(dtb, base: 0x9_e262_c000, width: 2560, height: 1600, stride: 10240, depth: 30)!
        withFDT(out) { fdt in
            var children = 0
            fdt.forEachChild(fdt.node(atPath: "/chosen")!) { _ in children += 1; return true }
            XCTAssertEqual(children, 1)                    // filled in, not duplicated
            let fb = fdt.node(atPath: "/chosen/framebuffer")!
            XCTAssertEqual(String(decoding: fdt.property(fb, "status")!.string, as: UTF8.self), "okay")
            XCTAssertEqual(fdt.property(fb, "reg")!.cells(2, at: 0), 0x9_e262_c000)
            XCTAssertNotNil(FDTFramebuffer.read(fdt))
        }
    }

    func testRunningTwiceLeavesOneNode() {
        let once = describe(makeDTB(), base: 0x9_e000_0000, width: 2560, height: 1600, stride: 10240, depth: 30)!
        let twice = describe(once, base: 0x9_e000_0000, width: 2560, height: 1600, stride: 10240, depth: 30)!
        withFDT(twice) { fdt in
            var children = 0
            fdt.forEachChild(fdt.node(atPath: "/chosen")!) { _ in children += 1; return true }
            XCTAssertEqual(children, 1)
            var entries = 0
            fdt.forEachReservation { _, _ in entries += 1 }
            XCTAssertEqual(entries, 1)
            XCTAssertEqual(fdt.property(fdt.node(atPath: "/chosen/framebuffer")!, "reg")!.length, 16)
        }
    }

    // MARK: - reading it back, the payload's half

    func testRoundTrip() {
        let out = describe(makeDTB(), base: 0x9_e262_c000, width: 2560, height: 1600,
                           stride: 10240, depth: 30)!
        withFDT(out) { fdt in
            let panel = FDTFramebuffer.read(fdt)!
            XCTAssertEqual(panel.base, 0x9_e262_c000)
            XCTAssertEqual(panel.width, 2560)
            XCTAssertEqual(panel.height, 1600)
            XCTAssertEqual(panel.strideBytes, 10240)
            XCTAssertEqual(panel.depth, 30)
        }
    }

    func testRoundTripWithChosenCellsAnd32Bit() {
        let out = describe(makeDTB(chosenCells: (1, 1)), base: 0x8000_0000, width: 640, height: 480,
                           stride: 2560, depth: 32)!
        withFDT(out) { fdt in
            let panel = FDTFramebuffer.read(fdt)!
            XCTAssertEqual(panel.base, 0x8000_0000)
            XCTAssertEqual(panel.strideBytes, 2560)
            XCTAssertEqual(panel.depth, 32)
        }
    }

    func testReadRejectsWhatItCannotDraw() {
        XCTAssertNil(withFDT(makeDTB()) { FDTFramebuffer.read($0) })   // no node at all
        // a format nobody here can pack
        var dtb = describe(makeDTB(), base: 0x8000_0000, width: 640, height: 480, stride: 2560, depth: 32)!
        dtb = rebuild(dtb, node: "/chosen/framebuffer", name: "format", value: Array("r5g6b5".utf8) + [0])!
        XCTAssertNil(withFDT(dtb) { FDTFramebuffer.read($0) })
        // a stride too narrow for the width it claims
        var narrow = describe(makeDTB(), base: 0x8000_0000, width: 640, height: 480, stride: 2560, depth: 32)!
        narrow = rebuild(narrow, node: "/chosen/framebuffer", name: "stride", value: [0, 0, 0x01, 0x00])!
        XCTAssertNil(withFDT(narrow) { FDTFramebuffer.read($0) })
    }

    /// The same single-property edit the loader makes, for the cases above.
    private func rebuild(_ src: [UInt8], node: String, name: String, value: [UInt8]) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: src.count + 256)
        var written: Int? = nil
        src.withUnsafeBufferPointer { c in
            let fdt = FDT(at: UInt64(UInt(bitPattern: c.baseAddress!)))!
            out.withUnsafeMutableBytes { o in
                Array(node.utf8).withUnsafeBufferPointer { n in
                    Array(name.utf8).withUnsafeBufferPointer { pn in
                        value.withUnsafeBufferPointer { v in
                            written = FDTEditor.rebuild(fdt, into: o.baseAddress!, capacity: o.count,
                                                        nodePath: n, name: pn, value: v)
                        }
                    }
                }
            }
        }
        guard let w = written else { return nil }
        return Array(out[0..<w])
    }
}

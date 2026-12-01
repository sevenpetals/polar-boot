// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class FDTEditorTests: XCTestCase {
    /// Minimal DTB: / { chosen { bootargs = "old"; }; memory { }; }
    private func makeDTB() -> [UInt8] {
        var s: [UInt8] = []
        func be32(_ v: UInt32) { s += [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
        func name(_ n: String) { let b = Array(n.utf8) + [0]; s += b; while s.count % 4 != 0 { s.append(0) } }
        var strings: [UInt8] = Array("bootargs".utf8) + [0]
        // struct
        be32(1); name("")
        be32(1); name("chosen")
        be32(3); be32(4); be32(0); s += Array("old".utf8) + [0]
        be32(2)
        be32(1); name("memory")
        be32(2)
        be32(2)
        be32(9)
        let structBlock = s
        s = []
        let rsv: [UInt8] = [UInt8](repeating: 0, count: 16)
        let structOff = 40 + rsv.count
        let stringsOff = structOff + structBlock.count
        let total = stringsOff + strings.count
        be32(0xd00dfeed); be32(UInt32(total)); be32(UInt32(structOff)); be32(UInt32(stringsOff)); be32(40)
        be32(17); be32(16); be32(0); be32(UInt32(strings.count)); be32(UInt32(structBlock.count))
        s += rsv + structBlock + strings
        strings = []
        return s
    }

    private func withFDT<T>(_ bytes: [UInt8], _ body: (FDT) -> T) -> T {
        bytes.withUnsafeBufferPointer { buf in
            body(FDT(at: UInt64(UInt(bitPattern: buf.baseAddress!)))!)
        }
    }

    private func rebuild(_ src: [UInt8], node: String, name: String, value: [UInt8],
                         reserve: (UInt64, UInt64)? = nil) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: src.count + 256)
        var written: Int? = nil
        withFDT(src) { fdt in
            out.withUnsafeMutableBytes { o in
                Array(node.utf8).withUnsafeBufferPointer { n in
                    Array(name.utf8).withUnsafeBufferPointer { pn in
                        value.withUnsafeBufferPointer { v in
                            written = FDTEditor.rebuild(fdt, into: o.baseAddress!, capacity: o.count, nodePath: n,
                                                        name: pn, value: v, reserve: reserve)
                        }
                    }
                }
            }
        }
        guard let w = written else { return nil }
        return Array(out[0..<w])
    }

    func testSourceParses() {
        let dtb = makeDTB()
        withFDT(dtb) { fdt in
            XCTAssertEqual(fdt.totalSize, dtb.count)
            let chosen = fdt.node(atPath: "/chosen")!
            XCTAssertEqual(String(decoding: fdt.property(chosen, "bootargs")!.string, as: UTF8.self), "old")
        }
    }

    func testAddsNewPropertyAndString() {
        let dtb = makeDTB()
        let value: [UInt8] = [0, 0, 0, 0, 0x58, 0, 0, 0]
        guard let out = rebuild(dtb, node: "/chosen", name: "linux,initrd-start", value: value) else { return XCTFail("rebuild") }
        withFDT(out) { fdt in
            XCTAssertEqual(fdt.totalSize, out.count)
            let chosen = fdt.node(atPath: "/chosen")!
            let p = fdt.property(chosen, "linux,initrd-start")!
            XCTAssertEqual(p.length, 8)
            XCTAssertEqual(p.cells(2, at: 0), 0x5800_0000)
            XCTAssertEqual(String(decoding: fdt.property(chosen, "bootargs")!.string, as: UTF8.self), "old")
            XCTAssertNotNil(fdt.node(atPath: "/memory"))
        }
    }

    func testReplacesExistingPropertyReusingItsName() {
        let dtb = makeDTB()
        guard let out = rebuild(dtb, node: "/chosen", name: "bootargs", value: Array("console=ttyAMA0".utf8) + [0]) else { return XCTFail("rebuild") }
        withFDT(out) { fdt in
            let chosen = fdt.node(atPath: "/chosen")!
            XCTAssertEqual(String(decoding: fdt.property(chosen, "bootargs")!.string, as: UTF8.self), "console=ttyAMA0")
            // strings block unchanged (header size_dt_strings at offset 32, big-endian)
            func stringsSize(_ b: [UInt8]) -> Int { Int(b[32]) << 24 | Int(b[33]) << 16 | Int(b[34]) << 8 | Int(b[35]) }
            XCTAssertEqual(stringsSize(out), stringsSize(dtb))
            // the old property was dropped, not just shadowed: struct block grew only by the value delta
            let srcStruct = withFDT(dtb) { $0.structSize }
            let delta = ((16 + 3) & ~3) - ((4 + 3) & ~3)     // "console=ttyAMA0\0" vs "old\0"
            XCTAssertEqual(fdt.structSize, srcStruct + delta)
        }
    }

    func testChainingTwoEdits() {
        let dtb = makeDTB()
        let a = rebuild(dtb, node: "/chosen", name: "linux,initrd-start", value: [0, 0, 0, 0, 0x58, 0, 0, 0])!
        let b = rebuild(a, node: "/chosen", name: "linux,initrd-end", value: [0, 0, 0, 0, 0x5a, 0, 0, 0])!
        withFDT(b) { fdt in
            let chosen = fdt.node(atPath: "/chosen")!
            XCTAssertEqual(fdt.property(chosen, "linux,initrd-start")!.cells(2, at: 0), 0x5800_0000)
            XCTAssertEqual(fdt.property(chosen, "linux,initrd-end")!.cells(2, at: 0), 0x5a00_0000)
        }
    }

    func testMissingParentFails() {
        // Only the last component may be missing — that one is created.
        XCTAssertNil(rebuild(makeDTB(), node: "/nope/framebuffer", name: "x", value: [1]))
        XCTAssertNil(rebuild(makeDTB(), node: "chosen", name: "x", value: [1]))
        XCTAssertNotNil(rebuild(makeDTB(), node: "/nope", name: "x", value: [1]))
    }

    // MARK: - creating a node

    func testCreatesMissingLeafNode() {
        let dtb = makeDTB()
        guard let out = rebuild(dtb, node: "/chosen/framebuffer", name: "compatible",
                                value: Array("simple-framebuffer".utf8) + [0]) else { return XCTFail("rebuild") }
        withFDT(out) { fdt in
            XCTAssertEqual(fdt.totalSize, out.count)
            let fb = fdt.node(atPath: "/chosen/framebuffer")!
            XCTAssertTrue(fdt.property(fb, "compatible")!.containsString("simple-framebuffer"))
            // the parent keeps its own property, and nothing else moved
            let chosen = fdt.node(atPath: "/chosen")!
            XCTAssertEqual(String(decoding: fdt.property(chosen, "bootargs")!.string, as: UTF8.self), "old")
            XCTAssertNil(fdt.property(chosen, "compatible"))
            XCTAssertNotNil(fdt.node(atPath: "/memory"))
        }
    }

    func testFillsTheCreatedNodeOnLaterPasses() {
        var dtb = rebuild(makeDTB(), node: "/chosen/framebuffer", name: "compatible",
                          value: Array("simple-framebuffer".utf8) + [0])!
        dtb = rebuild(dtb, node: "/chosen/framebuffer", name: "reg",
                      value: [0, 0, 0, 1, 0xf0, 0, 0, 0, 0, 0, 0, 0, 0, 0x7f, 0x90, 0])!
        dtb = rebuild(dtb, node: "/chosen/framebuffer", name: "width", value: [0, 0, 0x05, 0xa0])!
        withFDT(dtb) { fdt in
            let fb = fdt.node(atPath: "/chosen/framebuffer")!
            let reg = fdt.property(fb, "reg")!          // two address cells, two size cells
            XCTAssertEqual(reg.cells(2, at: 0), 0x1_f000_0000)
            XCTAssertEqual(reg.cells(2, at: 2), 0x7f_9000)
            XCTAssertEqual(fdt.property(fb, "width")!.u32, 1440)
            XCTAssertTrue(fdt.property(fb, "compatible")!.containsString("simple-framebuffer"))
            // one node, not one per pass
            var children = 0
            fdt.forEachChild(fdt.node(atPath: "/chosen")!) { _ in children += 1; return true }
            XCTAssertEqual(children, 1)
        }
    }

    /// libfdt stops looking for properties at the first subnode, so an edit
    /// after a node was created has to land ahead of it.
    func testPropertyGoesBeforeAnExistingSubnode() {
        let dtb = rebuild(makeDTB(), node: "/chosen/framebuffer", name: "compatible",
                          value: Array("simple-framebuffer".utf8) + [0])!
        let out = rebuild(dtb, node: "/chosen", name: "bootargs", value: Array("new".utf8) + [0])!
        withFDT(out) { fdt in
            XCTAssertEqual(tokenOrder(out, under: "chosen"), ["prop", "node:framebuffer"])
            let chosen = fdt.node(atPath: "/chosen")!
            XCTAssertEqual(String(decoding: fdt.property(chosen, "bootargs")!.string, as: UTF8.self), "new")
        }
    }

    /// What the target node's struct block holds, in order.
    private func tokenOrder(_ dtb: [UInt8], under wanted: String) -> [String] {
        func be32(_ o: Int) -> Int { Int(dtb[o]) << 24 | Int(dtb[o + 1]) << 16 | Int(dtb[o + 2]) << 8 | Int(dtb[o + 3]) }
        var off = be32(8)
        let end = off + be32(36)
        var depth = 0, targetDepth = -1
        var order: [String] = []
        func name(at o: Int) -> String {
            var n = 0
            while dtb[o + n] != 0 { n += 1 }
            return String(decoding: dtb[o..<(o + n)], as: UTF8.self)
        }
        while off + 4 <= end {
            switch be32(off) {
            case 1:
                let n = name(at: off + 4)
                if depth == targetDepth + 1 && targetDepth >= 0 { order.append("node:" + n) }
                if n == wanted && targetDepth < 0 { targetDepth = depth }
                depth += 1
                off = (off + 4 + n.utf8.count + 1 + 3) & ~3
            case 2:
                depth -= 1
                if depth == targetDepth { return order }
                off += 4
            case 3:
                if depth == targetDepth + 1 && targetDepth >= 0 { order.append("prop") }
                off = (off + 12 + be32(off + 4) + 3) & ~3
            case 4: off += 4
            default: return order
            }
        }
        return order
    }

    /// Siblings sit at the same depth as the target, so "drop the old
    /// property" has to mean the target's own, not everyone's at that depth.
    func testSiblingsKeepTheirOwnProperties() {
        var dtb = rebuild(makeDTB(), node: "/chosen/a", name: "mark", value: [1])!
        dtb = rebuild(dtb, node: "/chosen/b", name: "mark", value: [2])!
        dtb = rebuild(dtb, node: "/memory", name: "mark", value: [3])!
        withFDT(dtb) { fdt in
            XCTAssertEqual(fdt.property(fdt.node(atPath: "/chosen/a")!, "mark")!.bytes.first, 1)
            XCTAssertEqual(fdt.property(fdt.node(atPath: "/chosen/b")!, "mark")!.bytes.first, 2)
            XCTAssertEqual(fdt.property(fdt.node(atPath: "/memory")!, "mark")!.bytes.first, 3)
            XCTAssertEqual(String(decoding: fdt.property(fdt.node(atPath: "/chosen")!, "bootargs")!.string,
                                  as: UTF8.self), "old")
        }
    }

    /// Nodes nothing has a path to are reached by phandle — how the power
    /// domains behind a console get marked.
    func testAddressingByPhandle() {
        var dtb = rebuild(makeDTB(), node: "/chosen/pd", name: "phandle", value: [0, 0, 0, 0x2a])!
        var out = [UInt8](repeating: 0, count: dtb.count + 256)
        var written: Int? = nil
        withFDT(dtb) { fdt in
            XCTAssertEqual(fdt.node(phandle: 0x2a), fdt.node(atPath: "/chosen/pd"))
            out.withUnsafeMutableBytes { o in
                Array("marked".utf8).withUnsafeBufferPointer { n in
                    written = FDTEditor.rebuild(fdt, into: o.baseAddress!, capacity: o.count,
                                                target: .parentOfPhandle(0x2a), name: n,
                                                value: UnsafeBufferPointer(start: nil, count: 0))
                }
            }
        }
        dtb = Array(out[0..<written!])
        withFDT(dtb) { fdt in
            XCTAssertNotNil(fdt.property(fdt.node(atPath: "/chosen")!, "marked"))
            XCTAssertNil(fdt.property(fdt.node(atPath: "/chosen/pd")!, "marked"))
        }
    }

    // MARK: - memory reservations

    func testAppendsAReservation() {
        let out = rebuild(makeDTB(), node: "/chosen", name: "bootargs", value: Array("x".utf8) + [0],
                          reserve: (0x1_f000_0000, 0x7f_9000))!
        withFDT(out) { fdt in
            var entries: [(UInt64, UInt64)] = []
            fdt.forEachReservation { entries.append(($0, $1)) }
            XCTAssertEqual(entries.count, 1)
            XCTAssertEqual(entries.first?.0, 0x1_f000_0000)
            XCTAssertEqual(entries.first?.1, 0x7f_9000)
            // the struct block still parses after the block grew
            XCTAssertEqual(fdt.totalSize, out.count)
            XCTAssertNotNil(fdt.node(atPath: "/memory"))
        }
    }

    func testDoesNotDuplicateAReservation() {
        let once = rebuild(makeDTB(), node: "/chosen", name: "bootargs", value: Array("x".utf8) + [0],
                           reserve: (0x1_f000_0000, 0x7f_9000))!
        let twice = rebuild(once, node: "/chosen", name: "bootargs", value: Array("y".utf8) + [0],
                            reserve: (0x1_f000_0000, 0x7f_9000))!
        withFDT(twice) { fdt in
            var entries = 0
            fdt.forEachReservation { _, _ in entries += 1 }
            XCTAssertEqual(entries, 1)
        }
    }
}

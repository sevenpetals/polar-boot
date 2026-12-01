// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class FDTBuilderTests: XCTestCase {
    /// / { #address-cells = <2>; chosen { bootargs = "old"; }; memory { device_type = "memory"; }; }
    private func makeDTB() -> [UInt8] {
        var s: [UInt8] = []
        func be32(_ v: UInt32) { s += [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
        func name(_ n: String) { s += Array(n.utf8) + [0]; while s.count % 4 != 0 { s.append(0) } }
        var strings: [UInt8] = []
        var at: [String: UInt32] = [:]
        for w in ["#address-cells", "bootargs", "device_type"] {
            at[w] = UInt32(strings.count); strings += Array(w.utf8) + [0]
        }
        be32(1); name("")
        be32(3); be32(4); be32(at["#address-cells"]!); be32(2)
        be32(1); name("chosen")
        be32(3); be32(4); be32(at["bootargs"]!); s += Array("old\0".utf8)
        be32(2)
        be32(1); name("memory")
        be32(3); be32(7); be32(at["device_type"]!); s += Array("memory\0".utf8); s.append(0)
        be32(2)
        be32(2)
        be32(9)
        let structBlock = s
        s = []
        let rsv = [UInt8](repeating: 0, count: 16)
        let structOff = 40 + rsv.count, stringsOff = structOff + structBlock.count
        be32(0xd00dfeed); be32(UInt32(stringsOff + strings.count)); be32(UInt32(structOff))
        be32(UInt32(stringsOff)); be32(40); be32(17); be32(16); be32(0)
        be32(UInt32(strings.count)); be32(UInt32(structBlock.count))
        return s + rsv + structBlock + strings
    }

    /// Open `source`, run `body`, check the tree after every mutation, and
    /// hand back the packed result.
    private func edit(_ source: [UInt8], extra: Int = 4096,
                      _ body: (inout FDTBuilder) -> Void) -> [UInt8] {
        let capacity = source.count + extra
        var out = [UInt8](repeating: 0, count: capacity)
        var written = 0
        source.withUnsafeBufferPointer { src in
            let fdt = FDT(at: UInt64(UInt(bitPattern: src.baseAddress!)))!
            out.withUnsafeMutableBytes { raw in
                var b = FDTBuilder.open(fdt, into: raw.baseAddress!, capacity: capacity)!
                XCTAssertNil(b.view.validate(), "invalid right after open")
                body(&b)
                XCTAssertNil(b.view.validate(), "invalid after the edits")
                written = b.finish()
            }
        }
        return Array(out[0..<written])
    }

    private func withFDT<T>(_ b: [UInt8], _ body: (FDT) -> T) -> T {
        b.withUnsafeBufferPointer { body(FDT(at: UInt64(UInt(bitPattern: $0.baseAddress!)))!) }
    }
    private func buf(_ s: String, _ body: (UnsafeBufferPointer<UInt8>) -> Void) {
        Array(s.utf8).withUnsafeBufferPointer(body)
    }
    private func text(_ p: FDTProperty?) -> String? {
        guard let p else { return nil }
        return String(decoding: p.string, as: UTF8.self)
    }

    // MARK: - strings, at any length

    /// A kernel command line is routinely longer than any scratch buffer worth
    /// putting on a stack, and one silently cut short is a boot that fails for
    /// no visible reason.
    func testALongStringSurvivesWhole() {
        let long = String(repeating: "console=ttySAC0 polarboot=1 ", count: 12)
        XCTAssertGreaterThan(long.count, 300)
        let out = edit(makeDTB()) { b in
            let chosen = b.node(atPath: "/chosen")!
            buf(long) { XCTAssertTrue(b.setString(chosen, FDT.buf("bootargs"), $0)) }
            b.release(chosen)
        }
        withFDT(out) { fdt in
            let chosen = fdt.node(atPath: "/chosen")!
            XCTAssertEqual(text(fdt.property(chosen, "bootargs")), long)
            XCTAssertEqual(fdt.property(chosen, "bootargs")?.length, long.count + 1)
        }
    }

    /// `memory-region-names` and every other NUL-separated word list.
    func testStringsAppendAsAList() {
        let out = edit(makeDTB()) { b in
            let chosen = b.node(atPath: "/chosen")!
            XCTAssertTrue(b.setString(chosen, FDT.buf("names"), "first"))
            XCTAssertTrue(b.appendString(chosen, FDT.buf("names"), "second"))
            XCTAssertTrue(b.appendString(chosen, FDT.buf("names"), "third"))
            b.release(chosen)
        }
        withFDT(out) { fdt in
            let p = fdt.property(fdt.node(atPath: "/chosen")!, "names")!
            XCTAssertEqual(p.length, 6 + 7 + 6)
            XCTAssertTrue(p.containsString("first"))
            XCTAssertTrue(p.containsString("second"))
            XCTAssertTrue(p.containsString("third"))
            XCTAssertEqual(text(p), "first")
        }
    }

    // MARK: - the tree survives a round trip

    func testOpenAndFinishChangeNothing() {
        let source = makeDTB()
        let out = edit(source) { _ in }
        XCTAssertEqual(out.count, source.count)
        withFDT(out) { fdt in
            XCTAssertEqual(text(fdt.property(fdt.node(atPath: "/chosen")!, "bootargs")), "old")
            XCTAssertEqual(fdt.property(fdt.root, "#address-cells")?.u32, 2)
            XCTAssertNotNil(fdt.node(atPath: "/memory"))
        }
    }

    // MARK: - properties

    func testSetAddsAndReplaces() {
        let out = edit(makeDTB()) { b in
            let chosen = b.node(atPath: "/chosen")!
            buf("bootargs") { n in
                Array("new\0".utf8).withUnsafeBufferPointer { v in
                    XCTAssertTrue(b.setProperty(chosen, n, v))
                }
            }
            buf("stdout-path") { n in
                Array("serial0\0".utf8).withUnsafeBufferPointer { v in
                    XCTAssertTrue(b.setProperty(chosen, n, v))
                }
            }
        }
        withFDT(out) { fdt in
            let chosen = fdt.node(atPath: "/chosen")!
            XCTAssertEqual(text(fdt.property(chosen, "bootargs")), "new")
            XCTAssertEqual(text(fdt.property(chosen, "stdout-path")), "serial0")
        }
    }

    /// The bug that bit us in the old engine: siblings sit at the same depth,
    /// and "drop the old property of this name" must mean the target's own.
    func testSiblingsKeepTheirOwn() {
        let out = edit(makeDTB()) { b in
            let chosen = b.node(atPath: "/chosen")!
            let memory = b.node(atPath: "/memory")!
            buf("mark") { n in
                [UInt8(1)].withUnsafeBufferPointer { XCTAssertTrue(b.setProperty(chosen, n, $0)) }
                [UInt8(2)].withUnsafeBufferPointer { XCTAssertTrue(b.setProperty(memory, n, $0)) }
            }
        }
        withFDT(out) { fdt in
            XCTAssertEqual(fdt.property(fdt.node(atPath: "/chosen")!, "mark")?.bytes.first, 1)
            XCTAssertEqual(fdt.property(fdt.node(atPath: "/memory")!, "mark")?.bytes.first, 2)
            XCTAssertEqual(text(fdt.property(fdt.node(atPath: "/chosen")!, "bootargs")), "old")
        }
    }

    func testNewPropertiesLandBeforeTheFirstChild() {
        let out = edit(makeDTB()) { b in
            let root = b.root
            buf("model") { n in
                Array("test\0".utf8).withUnsafeBufferPointer { XCTAssertTrue(b.setProperty(root, n, $0)) }
            }
        }
        // walk the raw tokens: the root's properties must all precede /chosen
        var sawChild = false
        var propertyAfterChild = false
        withFDT(out) { fdt in
            var offset = fdt.structOffset
            var depth = 0
            while offset + 4 < fdt.structOffset + fdt.structSize {
                let token = out.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).byteSwapped }
                if token == 1 {
                    if depth == 1 { sawChild = true }
                    depth += 1
                    var n = 0
                    while out[offset + 4 + n] != 0 { n += 1 }
                    offset = (offset + 4 + n + 1 + 3) & ~3
                } else if token == 2 {
                    depth -= 1; offset += 4
                } else if token == 3 {
                    if depth == 1 && sawChild { propertyAfterChild = true }
                    let length = out.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self).byteSwapped }
                    offset = (offset + 12 + Int(length) + 3) & ~3
                } else { break }
            }
        }
        XCTAssertTrue(sawChild)
        XCTAssertFalse(propertyAfterChild, "a property after a subnode is invisible to libfdt")
    }

    func testAppendBuildsAValueUp() {
        let out = edit(makeDTB()) { b in
            let memory = b.node(atPath: "/memory")!
            buf("iommu-addresses") { n in
                XCTAssertTrue(b.appendU32(memory, n, 0x2a))       // creates it
                XCTAssertTrue(b.appendU64(memory, n, 0xf000_0000))
                XCTAssertTrue(b.appendU64(memory, n, 0x1_0000))
            }
        }
        withFDT(out) { fdt in
            let p = fdt.property(fdt.node(atPath: "/memory")!, "iommu-addresses")!
            XCTAssertEqual(p.length, 20)
            XCTAssertEqual(p.u32(at: 0), 0x2a)
            XCTAssertEqual(p.cells(2, at: 1), 0xf000_0000)
            XCTAssertEqual(p.cells(2, at: 3), 0x1_0000)
        }
    }

    func testDeleteProperty() {
        let out = edit(makeDTB()) { b in
            let chosen = b.node(atPath: "/chosen")!
            buf("bootargs") { XCTAssertTrue(b.deleteProperty(chosen, $0)) }
            buf("absent") { XCTAssertFalse(b.deleteProperty(chosen, $0)) }
        }
        withFDT(out) { fdt in
            XCTAssertNil(fdt.property(fdt.node(atPath: "/chosen")!, "bootargs"))
            XCTAssertNotNil(fdt.node(atPath: "/chosen"))
        }
    }

    // MARK: - nodes

    func testAddSubnodeWithARuntimeName() {
        let out = edit(makeDTB()) { b in
            let chosen = b.node(atPath: "/chosen")!
            var name = NameBuffer("framebuffer@")
            name.appendHex(0x9_e262_c000)
            let fb = name.withBuffer { b.addSubnode(chosen, named: $0) }
            XCTAssertNotNil(fb)
            buf("compatible") { n in
                Array("simple-framebuffer\0".utf8).withUnsafeBufferPointer {
                    XCTAssertTrue(b.setProperty(fb!, n, $0))
                }
            }
        }
        withFDT(out) { fdt in
            let fb = fdt.node(atPath: "/chosen/framebuffer")!       // bare name matches name@unit
            XCTAssertEqual(String(decoding: fdt.name(of: fb), as: UTF8.self), "framebuffer@9e262c000")
            XCTAssertTrue(fdt.property(fb, "compatible")!.containsString("simple-framebuffer"))
            XCTAssertEqual(text(fdt.property(fdt.node(atPath: "/chosen")!, "bootargs")), "old")
        }
    }

    func testSubnodeOrAddReuses() {
        let out = edit(makeDTB()) { b in
            let root = b.root
            buf("reserved-memory") { n in
                let first = b.subnodeOrAdd(root, named: n)
                let second = b.subnodeOrAdd(root, named: n)
                XCTAssertNotNil(first)
                XCTAssertNotNil(second)
            }
        }
        var count = 0
        withFDT(out) { fdt in
            fdt.forEachChild(fdt.root) { child in
                if FDT.equals(fdt.name(of: child), "reserved-memory") { count += 1 }
                return true
            }
        }
        XCTAssertEqual(count, 1)
    }

    func testDeleteNodeTakesTheSubtreeAndKillsRefsInside() {
        let out = edit(makeDTB()) { b in
            let chosen = b.node(atPath: "/chosen")!
            var name = NameBuffer("doomed")
            let inner = name.withBuffer { b.addSubnode(chosen, named: $0) }!
            buf("x") { n in [UInt8(1)].withUnsafeBufferPointer { _ = b.setProperty(inner, n, $0) } }
            XCTAssertTrue(b.isLive(inner))
            XCTAssertTrue(b.deleteNode(chosen))
            XCTAssertFalse(b.isLive(inner), "a reference inside a deleted subtree is dead")
            XCTAssertFalse(b.isLive(chosen))
        }
        withFDT(out) { fdt in
            XCTAssertNil(fdt.node(atPath: "/chosen"))
            XCTAssertNotNil(fdt.node(atPath: "/memory"))            // its sibling is untouched
        }
    }

    func testRenameNode() {
        let out = edit(makeDTB()) { b in
            let memory = b.node(atPath: "/memory")!
            var name = NameBuffer("memory@")
            name.appendHex(0x8_0000_0000)
            XCTAssertTrue(name.withBuffer { b.renameNode(memory, to: $0) })
            // the ref still points at it, and its properties are intact
            XCTAssertEqual(text(b.property(memory, "device_type")), "memory")
        }
        withFDT(out) { fdt in
            let memory = fdt.node(atPath: "/memory")!
            XCTAssertEqual(String(decoding: fdt.name(of: memory), as: UTF8.self), "memory@800000000")
            XCTAssertEqual(text(fdt.property(memory, "device_type")), "memory")
        }
    }

    // MARK: - the property that makes the port possible

    func testReferencesSurviveEditsElsewhere() {
        let out = edit(makeDTB()) { b in
            // take a reference to the *last* node, then grow an earlier one a
            // lot. The old engine invalidated every offset on every write.
            let memory = b.node(atPath: "/memory")!
            let chosen = b.node(atPath: "/chosen")!
            for i in 0..<16 {
                var name = NameBuffer("filler")
                name.appendDecimal(UInt64(i))
                name.withBuffer { n in
                    Array(repeating: UInt8(0xab), count: 64).withUnsafeBufferPointer { v in
                        XCTAssertTrue(b.setProperty(chosen, n, v))
                    }
                }
            }
            XCTAssertTrue(b.isLive(memory))
            XCTAssertEqual(text(b.property(memory, "device_type")), "memory",
                           "the reference drifted off its node")
            buf("late") { n in
                [UInt8(7)].withUnsafeBufferPointer { XCTAssertTrue(b.setProperty(memory, n, $0)) }
            }
        }
        withFDT(out) { fdt in
            XCTAssertEqual(fdt.property(fdt.node(atPath: "/memory")!, "late")?.bytes.first, 7)
            XCTAssertEqual(text(fdt.property(fdt.node(atPath: "/memory")!, "device_type")), "memory")
        }
    }

    // MARK: - reservations and phandles

    func testReservationsDedupAndKeepReferencesValid() {
        let out = edit(makeDTB()) { b in
            let memory = b.node(atPath: "/memory")!
            XCTAssertTrue(b.addReservation(0x9_e262_c000, 0xfa_0000))
            XCTAssertTrue(b.addReservation(0x9_e262_c000, 0xfa_0000))     // the same one again
            XCTAssertTrue(b.addReservation(0x8000_0000, 0x1000))
            XCTAssertEqual(text(b.property(memory, "device_type")), "memory",
                           "the struct block moved and the reference did not follow")
        }
        var entries: [(UInt64, UInt64)] = []
        withFDT(out) { fdt in
            fdt.forEachReservation { entries.append(($0, $1)) }
            XCTAssertNotNil(fdt.node(atPath: "/memory"))
        }
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].0, 0x9_e262_c000)
        XCTAssertEqual(entries[1].0, 0x8000_0000)
    }

    func testPhandleOrAssign() {
        let out = edit(makeDTB()) { b in
            let chosen = b.node(atPath: "/chosen")!
            let memory = b.node(atPath: "/memory")!
            let first = b.phandleOrAssign(chosen)
            let second = b.phandleOrAssign(memory)
            XCTAssertNotNil(first)
            XCTAssertNotNil(second)
            XCTAssertNotEqual(first, second)
            XCTAssertEqual(b.phandleOrAssign(chosen), first, "asking twice must not renumber")
        }
        withFDT(out) { fdt in
            let a = fdt.property(fdt.node(atPath: "/chosen")!, "phandle")!.u32!
            let b2 = fdt.property(fdt.node(atPath: "/memory")!, "phandle")!.u32!
            XCTAssertNotEqual(a, b2)
            XCTAssertEqual(fdt.node(phandle: a), fdt.node(atPath: "/chosen"))
            XCTAssertEqual(fdt.node(phandle: b2), fdt.node(atPath: "/memory"))
        }
    }

    // MARK: - limits

    func testRunningOutOfSpaceIsAClearNo() {
        let source = makeDTB()
        let capacity = source.count + 8
        var out = [UInt8](repeating: 0, count: capacity)
        source.withUnsafeBufferPointer { src in
            let fdt = FDT(at: UInt64(UInt(bitPattern: src.baseAddress!)))!
            out.withUnsafeMutableBytes { raw in
                var b = FDTBuilder.open(fdt, into: raw.baseAddress!, capacity: capacity)!
                let chosen = b.node(atPath: "/chosen")!
                var refused = false
                Array("this-name-will-not-fit".utf8).withUnsafeBufferPointer { n in
                    Array(repeating: UInt8(0), count: 256).withUnsafeBufferPointer { v in
                        refused = !b.setProperty(chosen, n, v)
                    }
                }
                XCTAssertTrue(refused)
                XCTAssertNil(b.view.validate(), "a refused edit must leave the tree intact")
            }
        }
    }

    func testRunningOutOfReferences() {
        _ = edit(makeDTB()) { b in
            var taken = 0
            for _ in 0..<(FDTBuilder.maxReferences + 4) {
                if b.node(atPath: "/memory") != nil { taken += 1 }
            }
            XCTAssertEqual(taken, FDTBuilder.maxReferences)
            b.releaseAll()
            XCTAssertNotNil(b.node(atPath: "/memory"))
        }
    }

    // MARK: - a real tree

    func testARealTreeSurvivesAWorkout() throws {
        guard let path = ProcessInfo.processInfo.environment["REAL_DTB"] else {
            throw XCTSkip("set REAL_DTB to a .dtb to run this")
        }
        let source = [UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))
        let before = withFDT(source) { census($0) }
        let out = edit(source, extra: 96 * 1024) { b in
            // the shape the carveout fixups have: create a node, take its
            // phandle, hang it off a device that was looked up earlier
            let root = b.root
            let reserved = Array("reserved-memory".utf8).withUnsafeBufferPointer {
                b.subnodeOrAdd(root, named: $0)
            }!
            for (i, address) in [UInt64(0x9_e544_c000), 0x9_e5448000, 0x9_e5388000].enumerated() {
                var name = NameBuffer("region")
                name.appendDecimal(UInt64(57 + i))
                name.append("@")
                name.appendHex(address)
                let region = name.withBuffer { b.addSubnode(reserved, named: $0) }!
                Array("compatible".utf8).withUnsafeBufferPointer { n in
                    Array("apple,asc-mem\0".utf8).withUnsafeBufferPointer { v in
                        XCTAssertTrue(b.setProperty(region, n, v))
                    }
                }
                Array("no-map".utf8).withUnsafeBufferPointer { XCTAssertTrue(b.setEmpty(region, $0)) }
                let phandle = b.phandleOrAssign(region)
                XCTAssertNotNil(phandle)
                let dcp = b.node(atPath: "/soc/dcp@231c00000")
                if let dcp {
                    Array("memory-region".utf8).withUnsafeBufferPointer { n in
                        XCTAssertTrue(b.appendU32(dcp, n, phandle!))
                    }
                    b.release(dcp)
                }
                b.release(region)
            }
        }
        let after = withFDT(out) { census($0) }
        XCTAssertEqual(after.nodes, before.nodes + 3)               // /reserved-memory was already there
        XCTAssertGreaterThan(after.properties, before.properties)
        if let outPath = ProcessInfo.processInfo.environment["REAL_DTB_OUT"] {
            try Data(out).write(to: URL(fileURLWithPath: outPath))
        }
    }

    private func census(_ fdt: FDT) -> (nodes: Int, properties: Int) {
        var nodes = 0, properties = 0
        fdt.forEachNode { node, _ in
            nodes += 1
            fdt.forEachProperty(node) { _, _ in properties += 1; return true }
            return true
        }
        return (nodes, properties)
    }
}

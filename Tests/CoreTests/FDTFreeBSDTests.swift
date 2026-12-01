// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// The tree a FreeBSD kernel booted directly is handed: no U-Boot to turn
/// `/memreserve/` into EFI reservations, and a command line the kernel only
/// reads behind its `FreeBSD:` guard.
final class FDTFreeBSDTests: XCTestCase {
    /// A root with the cells Apple's trees use, and optionally a
    /// `/reserved-memory` with cells of its own.
    private func tree(reservedCells: (UInt32, UInt32)? = nil) -> [UInt8] {
        TreeFixtures.edit(TreeFixtures.emptyTree()) { b in
            let root = b.root
            XCTAssertTrue(b.setU32(root, FDT.buf("#address-cells"), 2))
            XCTAssertTrue(b.setU32(root, FDT.buf("#size-cells"), 2))
            if let (a, s) = reservedCells {
                let reserved = b.addSubnode(root, named: FDT.buf("reserved-memory"))!
                XCTAssertTrue(b.setU32(reserved, FDT.buf("#address-cells"), a))
                XCTAssertTrue(b.setU32(reserved, FDT.buf("#size-cells"), s))
                XCTAssertTrue(b.setEmpty(reserved, FDT.buf("ranges")))
            }
            b.releaseAll()
        }
    }

    private func bootargs(_ bytes: [UInt8]) -> String? {
        TreeFixtures.withTree(bytes) { fdt in
            guard let chosen = fdt.node(atPath: "/chosen"),
                  let p = fdt.property(chosen, "bootargs") else { return nil }
            // Exactly one terminator, at the end: one string, not a list.
            XCTAssertEqual(p.bytes.last, 0)
            XCTAssertEqual(p.bytes.filter { $0 == 0 }.count, 1)
            return String(decoding: p.string, as: UTF8.self)
        }
    }

    /// (name, reg cells, no-map) for every child of `/reserved-memory`.
    private func reserved(_ bytes: [UInt8]) -> [(String, [UInt64], Bool)] {
        TreeFixtures.withTree(bytes) { fdt in
            guard let parent = fdt.node(atPath: "/reserved-memory") else { return [] }
            let cells = fdt.cells(of: parent)
            var out: [(String, [UInt64], Bool)] = []
            fdt.forEachNode { node, up in
                guard up == parent else { return true }
                var reg: [UInt64] = []
                if let p = fdt.property(node, "reg"),
                   let a = p.cells(cells.address, at: 0),
                   let s = p.cells(cells.size, at: cells.address) { reg = [a, s] }
                out.append((String(decoding: fdt.name(of: node), as: UTF8.self), reg,
                            fdt.property(node, "no-map") != nil))
                return true
            }
            return out
        }
    }

    private func withBytes<R>(_ s: String, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        Array(s.utf8).withUnsafeBufferPointer(body)
    }

    // MARK: - the command line

    func testTheGuardIsMatchedIgnoringCase() {
        XCTAssertTrue(withBytes("FreeBSD:-v") { FDTFreeBSD.hasGuard($0) })
        XCTAssertTrue(withBytes("freebsd:") { FDTFreeBSD.hasGuard($0) })
        XCTAssertFalse(withBytes("FreeBSD") { FDTFreeBSD.hasGuard($0) })
        XCTAssertFalse(withBytes("-v FreeBSD:") { FDTFreeBSD.hasGuard($0) })
    }

    func testTheGuardIsPrependedOnce() {
        let line = "vfs.root.mountfrom=ufs:/dev/ufs/m6root hw.apple_ans.poll=1"
        let out = TreeFixtures.edit(tree()) { b in
            let chosen = b.node(.path(FDT.buf("/chosen")))!
            XCTAssertEqual(withBytes(line) { FDTFreeBSD.setBootargs(&b, chosen, $0) }, .ok)
        }
        XCTAssertEqual(bootargs(out), "FreeBSD:" + line)

        let already = TreeFixtures.edit(tree()) { b in
            let chosen = b.node(.path(FDT.buf("/chosen")))!
            XCTAssertEqual(withBytes("FreeBSD:-v") { FDTFreeBSD.setBootargs(&b, chosen, $0) }, .ok)
        }
        XCTAssertEqual(bootargs(already), "FreeBSD:-v")
    }

    /// The kernel copies 512 bytes and drops the rest without a word, and with
    /// no loader.conf the tail is where the root device usually is.
    func testACommandLineTheKernelWouldCutIsRefused() {
        let fits = String(repeating: "x", count: FDTFreeBSD.maxCommandLine - 8)
        let out = TreeFixtures.edit(tree(), extra: 4096) { b in
            let chosen = b.node(.path(FDT.buf("/chosen")))!
            XCTAssertEqual(withBytes(fits) { FDTFreeBSD.setBootargs(&b, chosen, $0) }, .ok)
            XCTAssertEqual(withBytes(fits + "x") { FDTFreeBSD.setBootargs(&b, chosen, $0) },
                           .tooLong)
        }
        XCTAssertEqual(bootargs(out)?.utf8.count, FDTFreeBSD.maxCommandLine)
    }

    // MARK: - reservations

    func testEveryReservationBecomesANoMapNode() {
        let out = TreeFixtures.edit(tree()) { b in
            // M6 addresses: DRAM starts at 0x100_0000_0000 there.
            XCTAssertTrue(b.addReservation(0x100_0080_0000, 0x2_8000))
            XCTAssertTrue(b.addReservation(0x100_0040_0000, 0x11_0000))
            XCTAssertTrue(FDTFreeBSD.mirrorReservations(&b))
        }
        let nodes = reserved(out).sorted { $0.0 < $1.0 }
        XCTAssertEqual(nodes.map { $0.0 }, ["memreserve@10000400000", "memreserve@10000800000"])
        XCTAssertEqual(nodes.first?.1, [0x100_0040_0000, 0x11_0000])
        XCTAssertEqual(nodes.last?.1, [0x100_0080_0000, 0x2_8000])
        XCTAssertTrue(nodes.allSatisfy { $0.2 })
        // The header entries stay, for anything that does read them.
        var kept = 0
        TreeFixtures.withTree(out) { fdt in fdt.forEachReservation { _, _ in kept += 1 } }
        XCTAssertEqual(kept, 2)
        // A tree with no /reserved-memory gets one the kernel can parse.
        TreeFixtures.withTree(out) { fdt in
            let parent = fdt.node(atPath: "/reserved-memory")!
            XCTAssertEqual(fdt.property(parent, "#address-cells")?.u32, 2)
            XCTAssertEqual(fdt.property(parent, "#size-cells")?.u32, 2)
            XCTAssertNotNil(fdt.property(parent, "ranges"))
        }
    }

    /// `fdt_foreach_reserved_mem` reads children with `/reserved-memory`'s own
    /// cells, not the root's.
    func testTheParentsCellsAreTheOnesUsed() {
        let out = TreeFixtures.edit(tree(reservedCells: (2, 1))) { b in
            XCTAssertTrue(b.addReservation(0x8_0041_0000, 0x11_0000))
            XCTAssertTrue(FDTFreeBSD.mirrorReservations(&b))
        }
        TreeFixtures.withTree(out) { fdt in
            let node = fdt.node(atPath: "/reserved-memory/memreserve@800410000")!
            XCTAssertEqual(fdt.property(node, "reg")?.length, 12)
        }
        XCTAssertEqual(reserved(out).first?.1, [0x8_0041_0000, 0x11_0000])
    }

    func testNoReservationsLeavesTheTreeAlone() {
        let source = tree()
        let out = TreeFixtures.edit(source) { b in XCTAssertTrue(FDTFreeBSD.mirrorReservations(&b)) }
        XCTAssertEqual(out, source)
    }

    // MARK: - through the real sequence

    private func prepared(_ payload: PayloadKind, bootargs line: String) -> ([UInt8], DeviceTreePreparation.Failure?) {
        var failure: DeviceTreePreparation.Failure?
        let out = Array(line.utf8).withUnsafeBufferPointer { args in
            TreeFixtures.edit(tree(), extra: 4096) { b in
                var facts = MachineFacts(bootargs: args,
                                         treeBuffer: (base: 0x100_063d_0000, size: 0x2_8000),
                                         image: (base: 0x100_0041_0000, size: 0x11_0000))
                facts.payload = payload
                failure = DeviceTreePreparation.apply(&b, facts: facts, environment: NoEnvironment())
            }
        }
        return (out, failure)
    }

    func testTheFreeBSDPayloadGetsBothEdits() {
        let (out, failure) = prepared(.freebsd, bootargs: "-v")
        XCTAssertNil(failure)
        XCTAssertEqual(bootargs(out), "FreeBSD:-v")
        let nodes = reserved(out).sorted { $0.0 < $1.0 }
        XCTAssertEqual(nodes.map { $0.0 }, ["memreserve@10000410000", "memreserve@100063d0000"])
        XCTAssertTrue(nodes.allSatisfy { $0.2 })
    }

    /// Linux, and U-Boot in front of anything, still get m1n1's tree.
    func testTheLinuxPayloadGetsNeither() {
        let (out, failure) = prepared(.linux, bootargs: "-v")
        XCTAssertNil(failure)
        XCTAssertEqual(bootargs(out), "-v")
        XCTAssertTrue(reserved(out).isEmpty)
    }

    func testTheSequenceRefusesALongCommandLine() {
        let (_, failure) = prepared(.freebsd, bootargs: String(repeating: "x", count: 505))
        XCTAssertEqual(failure, .bootargsTooLong)
    }

    // MARK: - where things may sit

    func testTheKernelMustBeAlignedAndInsideOneGigabyte() {
        let gib: UInt64 = 1 << 30
        XCTAssertTrue(FDTFreeBSD.kernelFits(base: 0x10_0000_0000 + 0x20_0000,
                                            end: 0x10_0000_0000 + 0x20_0000 + 0x130_0000))
        // not on a 2 MiB boundary
        XCTAssertFalse(FDTFreeBSD.kernelFits(base: 0x10_0000_4000, end: 0x10_0130_0000))
        // ending exactly on the boundary is still inside
        XCTAssertTrue(FDTFreeBSD.kernelFits(base: gib - 0x20_0000, end: gib))
        // one byte over is not
        XCTAssertFalse(FDTFreeBSD.kernelFits(base: gib - 0x20_0000, end: gib + 1))
    }

    func testTheTreeMustSitInsideOneTwoMegabyteBlock() {
        let block: UInt64 = 2 << 20
        XCTAssertTrue(FDTFreeBSD.treeFits(base: 0x10_063d_0000, size: 0x2_8000))
        XCTAssertTrue(FDTFreeBSD.treeFits(base: block - 0x2_8000, size: 0x2_8000))
        XCTAssertFalse(FDTFreeBSD.treeFits(base: block - 0x2_8000, size: 0x2_8001))
        XCTAssertFalse(FDTFreeBSD.treeFits(base: 0, size: 0))
    }
}

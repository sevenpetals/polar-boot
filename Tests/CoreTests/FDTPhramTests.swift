// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// `phram` regions: memory a payload is told to expose as an MTD device. The
/// only one so far is Apple's own tree, which is worth having because the Asahi
/// tools read it back out of `/dev/mtd*` — and because nothing has to be
/// allocated or copied for it, only written down.
final class FDTPhramTests: XCTestCase {
    private func tree() -> [UInt8] {
        TreeFixtures.edit(TreeFixtures.emptyTree()) { b in
            let root = b.root
            XCTAssertTrue(b.setU32(root, FDT.buf("#address-cells"), 2))
            XCTAssertTrue(b.setU32(root, FDT.buf("#size-cells"), 2))
            let reserved = b.addSubnode(root, named: FDT.buf("reserved-memory"))!
            XCTAssertTrue(b.setU32(reserved, FDT.buf("#address-cells"), 2))
            XCTAssertTrue(b.setU32(reserved, FDT.buf("#size-cells"), 2))
            b.releaseAll()
        }
    }

    private func node(_ bytes: [UInt8], _ path: StaticString) -> ([UInt64], String, String)? {
        TreeFixtures.withTree(bytes) { fdt in
            guard let node = fdt.node(atPath: path), let reg = fdt.property(node, "reg") else {
                return nil
            }
            var cells: [UInt64] = []
            var i = 0
            while let v = reg.cells(2, at: i * 2) { cells.append(v); i += 1 }
            let label = fdt.property(node, "label").map { String(decoding: $0.string, as: UTF8.self) }
            let compatible = fdt.property(node, "compatible")
                .map { String(decoding: $0.string, as: UTF8.self) }
            return (cells, label ?? "", compatible ?? "")
        }
    }

    func testTheADTIsDescribedWhereItAlreadyIs() {
        let out = TreeFixtures.edit(tree()) { b in
            XCTAssertTrue(FDTPhram.setADT(&b, region: (base: 0x8_0468_8000, size: 0x5c000)))
        }
        guard let (reg, label, compatible) = node(out, "/reserved-memory/flash@804688000") else {
            return XCTFail("no flash@804688000")
        }
        XCTAssertEqual(reg, [0x8_0468_8000, 0x5c000])
        XCTAssertEqual(label, "adt")
        XCTAssertEqual(compatible, "phram")
    }

    /// `phram` maps whole pages, so a length that is not one gets rounded up —
    /// the kernel refuses a partial page outright.
    func testTheRegionIsRoundedUpToAWholePage() {
        let out = TreeFixtures.edit(tree()) { b in
            XCTAssertTrue(FDTPhram.setADT(&b, region: (base: 0x8_0468_8000, size: 0x5c001)))
        }
        XCTAssertEqual(node(out, "/reserved-memory/flash@804688000")?.0, [0x8_0468_8000, 0x60000])
    }

    /// `no-map`, so U-Boot carves it out of the EFI map and FreeBSD does not
    /// allocate over the live ADT. m1n1 leaves it mappable; we
    /// cannot, because our tree reaches a kernel that reclaims whatever is not
    /// `no-map`.
    func testTheRegionIsReserved() {
        let out = TreeFixtures.edit(tree()) { b in
            XCTAssertTrue(FDTPhram.setADT(&b, region: (base: 0x8_0468_8000, size: 0x5c000)))
        }
        TreeFixtures.withTree(out) { fdt in
            let node = fdt.node(atPath: "/reserved-memory/flash@804688000")!
            XCTAssertNotNil(fdt.property(node, "no-map"))
            XCTAssertNotNil(fdt.property(node, "phandle"))
        }
    }

    /// It sits inside usable RAM, so `/memory` should leave it alone rather than
    /// add it back as a region of its own.
    func testItDoesNotBecomeItsOwnMemoryRegion() {
        let out = TreeFixtures.edit(tree()) { b in
            let root = b.root
            let memory = b.addSubnode(root, named: FDT.buf("memory@800000000"))!
            XCTAssertTrue(b.setString(memory, FDT.buf("device_type"), "memory"))
            XCTAssertTrue(b.setRegPair(memory, FDT.buf("reg"), address: 0, size: 0, cells: (2, 2)))
            b.release(memory)
            XCTAssertTrue(FDTPhram.setADT(&b, region: (base: 0x8_0468_8000, size: 0x5c000)))
            XCTAssertEqual(FDTMemory.setUsableRAM(&b, base: 0x8_0207_8000, size: 0x1_dd65_4000,
                                                 pageSize: 16 * 1024), .ok)
        }
        XCTAssertEqual(node(out, "/memory")?.0, [0x8_0207_8000, 0x1_dd65_4000])
    }

    func testNoADTMeansNoNode() {
        let out = TreeFixtures.edit(tree()) { b in
            XCTAssertTrue(FDTPhram.setADT(&b, region: (base: 0, size: 0)))
        }
        TreeFixtures.withTree(out) { fdt in
            var children = 0
            fdt.forEachChild(fdt.node(atPath: "/reserved-memory")!) { _ in children += 1; return true }
            XCTAssertEqual(children, 0)
        }
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// `/memory`, and the reserved regions that have to be added back to it.
///
/// The fixture set exercises exactly one shape of this — the one that machine
/// had that boot. The three ways m1n1 refuses a memory map never happen there,
/// which is precisely why they are worth a test: a region that straddles the
/// edge of usable RAM, one that is not page aligned, and too many of them.
final class FDTMemoryTests: XCTestCase {
    static let base: UInt64 = 0x8_0000_0000
    static let size: UInt64 = 0x1_0000_0000            // usable: 8_00000000..9_00000000
    static let page: UInt64 = 16 * 1024

    /// A tree with `/memory` and a `/reserved-memory` holding `regions`, each
    /// `(name, start, size, no-map, status)`.
    private func tree(_ regions: [(String, UInt64, UInt64, Bool, String?)]) -> [UInt8] {
        TreeFixtures.edit(TreeFixtures.emptyTree()) { b in
            let root = b.root
            XCTAssertTrue(b.setU32(root, FDT.buf("#address-cells"), 2))
            XCTAssertTrue(b.setU32(root, FDT.buf("#size-cells"), 2))
            let memory = b.addSubnode(root, named: FDT.buf("memory@800000000"))!
            XCTAssertTrue(b.setString(memory, FDT.buf("device_type"), "memory"))
            XCTAssertTrue(b.setRegPair(memory, FDT.buf("reg"), address: 0, size: 0, cells: (2, 2)))
            b.release(memory)
            let reserved = b.addSubnode(root, named: FDT.buf("reserved-memory"))!
            XCTAssertTrue(b.setU32(reserved, FDT.buf("#address-cells"), 2))
            XCTAssertTrue(b.setU32(reserved, FDT.buf("#size-cells"), 2))
            for (name, start, size, noMap, status) in regions {
                let node = Array(name.utf8).withUnsafeBufferPointer { b.addSubnode(reserved, named: $0) }!
                XCTAssertTrue(b.setRegPair(node, FDT.buf("reg"), address: start, size: size,
                                           cells: (2, 2)))
                if noMap { XCTAssertTrue(b.setEmpty(node, FDT.buf("no-map"))) }
                if let status {
                    XCTAssertTrue(Array(status.utf8).withUnsafeBufferPointer {
                        b.setString(node, FDT.buf("status"), $0)
                    })
                }
                b.release(node)
            }
            b.releaseAll()
        }
    }

    private func split(_ source: [UInt8]) -> (FDTMemory.Outcome, [UInt64]) {
        var outcome = FDTMemory.Outcome.ok
        let out = TreeFixtures.edit(source) { b in
            outcome = FDTMemory.setUsableRAM(&b, base: Self.base, size: Self.size,
                                            pageSize: Self.page)
        }
        guard outcome == .ok else { return (outcome, []) }
        let cells = TreeFixtures.withTree(out) { fdt -> [UInt64] in
            guard let node = fdt.node(atPath: "/memory"),
                  let reg = fdt.property(node, "reg") else { return [] }
            var values: [UInt64] = []
            var i = 0
            while let v = reg.cells(2, at: i * 2) { values.append(v); i += 1 }
            return values
        }
        return (outcome, cells)
    }

    func testTheUsableSpanIsTheFirstRegion() {
        let (outcome, cells) = split(tree([]))
        XCTAssertEqual(outcome, .ok)
        XCTAssertEqual(cells, [Self.base, Self.size])
    }

    func testRegionsOutsideTheSpanComeBackInChildOrder() {
        let below: UInt64 = Self.base - 0x8000
        let above: UInt64 = Self.base + Self.size + 0x4000
        let (outcome, cells) = split(tree([
            ("above", above, Self.page, false, nil),
            ("inside", Self.base + 0x10_0000, Self.page, false, nil),
            ("below", below, 0x8000, false, nil),
        ]))
        XCTAssertEqual(outcome, .ok)
        // the span, then the two that fall outside it, in the order the tree
        // lists them — a region already inside the span is left alone.
        //
        // That order is the *tree's*, not the order they were added: a new
        // subnode goes in before the parent's existing children, which is what
        // libfdt does and therefore what m1n1's trees look like. So "below",
        // added last, is listed first.
        XCTAssertEqual(cells, [Self.base, Self.size, below, 0x8000, above, Self.page])
    }

    func testNoMapAndDisabledRegionsAreLeftOut() {
        let above: UInt64 = Self.base + Self.size + 0x4000
        let (outcome, cells) = split(tree([
            ("nomap", above, Self.page, true, nil),
            ("off", above + Self.page, Self.page, false, "disabled"),
            ("on", above + 2 * Self.page, Self.page, false, "okay"),
        ]))
        XCTAssertEqual(outcome, .ok)
        XCTAssertEqual(cells, [Self.base, Self.size, above + 2 * Self.page, Self.page])
    }

    func testARegionStraddlingTheBottomIsRefused() {
        let (outcome, _) = split(tree([("straddle", Self.base - Self.page, 2 * Self.page, false, nil)]))
        XCTAssertEqual(outcome, .badMap)
    }

    func testARegionStraddlingTheTopIsRefused() {
        let top = Self.base + Self.size
        let (outcome, _) = split(tree([("straddle", top - Self.page, 2 * Self.page, false, nil)]))
        XCTAssertEqual(outcome, .badMap)
    }

    func testAMisalignedRegionIsRefused() {
        let above = Self.base + Self.size + 0x4000
        let (outcome, _) = split(tree([("odd", above + 0x200, Self.page, false, nil)]))
        XCTAssertEqual(outcome, .badMap)
        let (other, _) = split(tree([("odd-size", above, Self.page + 0x200, false, nil)]))
        XCTAssertEqual(other, .badMap)
    }

    func testMoreRegionsThanAKernelWillTakeIsRefused() {
        let above = Self.base + Self.size + Self.page
        var regions: [(String, UInt64, UInt64, Bool, String?)] = []
        for i in 0..<FDTMemory.maxRegions {
            regions.append(("r\(i)", above + UInt64(i) * 2 * Self.page, Self.page, false, nil))
        }
        // 32 reserved regions plus the span itself is one too many
        let (outcome, _) = split(tree(regions))
        XCTAssertEqual(outcome, .badMap)
        // one fewer fits exactly
        let (fits, cells) = split(tree(Array(regions.dropLast())))
        XCTAssertEqual(fits, .ok)
        XCTAssertEqual(cells.count, 2 * FDTMemory.maxRegions)
    }

    /// The two reservations only the machine can fill in, so the host has to
    /// be the thing that checks they are written at all.
    func testTheTreeAndTheImageAreReserved() {
        let out = TreeFixtures.edit(tree([])) { b in
            let facts = MachineFacts(treeBuffer: (base: 0x8063d_0000, size: 0x2_8002),
                                     image: (base: 0x8041_0000, size: 0x11_0000))
            XCTAssertNil(DeviceTreePreparation.apply(&b, facts: facts, environment: NoEnvironment()))
        }
        var seen: [(UInt64, UInt64)] = []
        TreeFixtures.withTree(out) { fdt in
            fdt.forEachReservation { address, size in seen.append((address, size)) }
        }
        XCTAssertEqual(seen.count, 2)
        XCTAssertEqual(seen.first?.0, 0x8063d_0000)
        XCTAssertEqual(seen.first?.1, 0x2_8002)
        XCTAssertEqual(seen.last?.0, 0x8041_0000)
    }
}

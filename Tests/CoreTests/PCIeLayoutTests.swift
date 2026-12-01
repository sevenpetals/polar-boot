// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
import Foundation
@testable import PolarBootCore

/// Where the PCIe root complex is, pinned against the J313's own ADT — the
/// addresses m1n1's `pcie_init` computes for this machine, read back through
/// its proxy (`adt["/arm-io/apcie"].get_reg(n)`), and the shape of its `reg`
/// (six shared windows, then five per port). The fuse tables are m1n1's data
/// and need no fixture.
final class PCIeLayoutTests: XCTestCase {
    private func loadADT() throws -> [UInt8] {
        guard let dir = ProcessInfo.processInfo.environment["POLAR_FIXTURES"] else {
            throw XCTSkip("set POLAR_FIXTURES to a directory from Tools/capture_fixtures.py")
        }
        let root = URL(fileURLWithPath: NSString(string: dir).expandingTildeInPath)
        return [UInt8](try Data(contentsOf: root.appendingPathComponent("adt.bin")))
    }

    private func withLayout(_ body: (ADT, ADT.Node, PCIeLayout) -> Void) throws {
        let bytes = try loadADT()
        bytes.withUnsafeBufferPointer { buffer in
            guard let adt = ADT(at: UInt64(UInt(bitPattern: buffer.baseAddress!)), size: buffer.count),
                  let armIO = adt.node(atPath: "arm-io") else {
                return XCTFail("the fixture's adt.bin does not parse")
            }
            guard let layout = PCIeLayout.discover(adt, armIO: armIO) else {
                return XCTFail("no t8103-family apcie in the fixture ADT")
            }
            body(adt, armIO, layout)
        }
    }

    func testSharedWindowsResolveThroughArmIO() throws {
        try withLayout { _, _, pcie in
            XCTAssertEqual(pcie.family, .t8103)
            XCTAssertEqual(pcie.configBase, 0x6_9000_0000)      // ECAM
            XCTAssertEqual(pcie.rcBase, 0x6_8000_0000)
            XCTAssertEqual(pcie.phyBase, 0x6_8008_0000)
            XCTAssertEqual(pcie.phyIPBase, 0x6_800c_0000)
            XCTAssertEqual(pcie.axiBase, 0x6_8c00_0000)
            // The fuse block is in arm-io's first window, which does not start
            // at its own address: 0x3d2bc000 + 0x200000000.
            XCTAssertEqual(pcie.fuseBase, 0x2_3d2b_c000)
        }
    }

    func testRegShapeIsSixSharedThenFivePerPort() throws {
        try withLayout { adt, armIO, pcie in
            XCTAssertEqual(pcie.portCount, 3)
            XCTAssertEqual(pcie.regsPerPort, 5)                  // config, LTSSM, PHY, PHY IP, Intr2AXI
            XCTAssertEqual(pcie.portWindow(adt, armIO: armIO, port: 0, .config), 0x6_8100_0000)
            XCTAssertEqual(pcie.portWindow(adt, armIO: armIO, port: 0, .ltssm), 0x6_8101_0000)
            XCTAssertEqual(pcie.portWindow(adt, armIO: armIO, port: 0, .phy), 0x6_8008_4000)
            XCTAssertEqual(pcie.portWindow(adt, armIO: armIO, port: 0, .phyIP), 0x6_800c_8000)
            XCTAssertEqual(pcie.portWindow(adt, armIO: armIO, port: 0, .intr2axi), 0x6_8100_c000)
            XCTAssertEqual(pcie.portWindow(adt, armIO: armIO, port: 2, .config), 0x6_8300_0000)
            // Root port N's config space is bus 0, device N.
            XCTAssertEqual(pcie.portConfig(0), 0x6_9000_0000)
            XCTAssertEqual(pcie.portConfig(1), 0x6_9000_8000)
        }
    }

    func testOnlyBridgeZeroExistsAndCarriesItsTunables() throws {
        try withLayout { adt, _, pcie in
            guard let bridge = pcie.bridge(adt, port: 0) else { return XCTFail("no pci-bridge0") }
            XCTAssertNil(pcie.bridge(adt, port: 1), "#ports says 3 but the J313 carries only bridge 0")
            XCTAssertNil(pcie.bridge(adt, port: 2))
            // Gen 2 for the BCM4378, and no device override in play.
            XCTAssertEqual(pcie.maximumLinkSpeed(adt, bridge: bridge), 2)
            // Every list the sequence applies is present and in the 24-byte form.
            PCIeLayout.forEachControllerTunable { name, _ in
                guard let p = adt.property(pcie.node, name) else { return XCTFail("apcie lacks \(name)") }
                XCTAssertEqual(p.length % Tunables.wideEntrySize, 0, "\(name)")
                XCTAssertGreaterThan(p.length, 0, "\(name)")
            }
            PCIeLayout.forEachPortTunable { name in
                guard let p = adt.property(bridge, name) else { return XCTFail("pci-bridge0 lacks \(name)") }
                XCTAssertEqual(p.length % Tunables.wideEntrySize, 0, "\(name)")
                XCTAssertGreaterThan(p.length, 0, "\(name)")
            }
        }
    }

    func testFuseTablesAreWellFormed() {
        // m1n1's tables have 11, 11 and 12 rows; every field fits a 32-bit
        // fuse word and lands inside a 32-bit target register.
        var counts: [PCIeLayout.Family: Int] = [:]
        for family in [PCIeLayout.Family.t8103, .t6000, .t8112] {
            PCIeLayout.forEachFuse(family) { source, target, sourceBit, targetBit, width in
                counts[family, default: 0] += 1
                XCTAssertEqual(source % 4, 0); XCTAssertEqual(target % 4, 0)
                XCTAssertGreaterThan(width, 0)
                XCTAssertLessThanOrEqual(sourceBit + width, 32)
                XCTAssertLessThanOrEqual(targetBit + width, 32)
            }
        }
        XCTAssertEqual(counts[.t8103], 11)
        XCTAssertEqual(counts[.t6000], 11)
        XCTAssertEqual(counts[.t8112], 12)
    }
}

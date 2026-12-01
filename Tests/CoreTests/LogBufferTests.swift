// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// The console ring, and the order of the carvings — which is the part that
/// decides four addresses in the device tree, so it is the part worth pinning.
final class LogBufferTests: XCTestCase {
    private static let base: UInt64 = 0x8_0207_8000
    private static let size: UInt64 = 0x1_dd65_4000

    override func setUp() {
        TopOfMemory.start(base: Self.base, size: Self.size)
        TopOfMemoryPlan.forget()
    }

    private func le64(_ v: UInt64) -> [UInt8] { (0..<8).map { UInt8((v >> (UInt64($0) * 8)) & 0xff) } }
    private func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (UInt32($0) * 8)) & 0xff) } }

    private func adt() -> SyntheticADT {
        let root = SyntheticADT("device-tree")
        let chosen = root.child("chosen")
        chosen.bytes("chip-id", le32(0x8103))
        chosen.string("firmware-version", "iBoot-8422.141.2", padTo: 256)
        var ranges: [UInt8] = []
        ranges += le64(0x8_00b0_c000) + le64(0) + le64(0x8_00b0_c000) + le32(0xa2_4000) + le32(0)
        ranges += le64(0x8_01b5_0000) + le64(0xa2_4000) + le64(0xf_00a2_4000) + le32(0x43_0000) + le32(0)
        root.child("arm-io").child("isp").bytes("segment-ranges", ranges)
        return root
    }

    /// m1n1 carves the ISP's heap first and the log second, and those two
    /// addresses are in its tree. Ours have to be the same ones.
    func testTheLogIsTheSecondCarvingAndLandsWhereM1n1sDid() {
        adt().withADT { TopOfMemoryPlan.carveAll(adt: $0) }
        XCTAssertEqual(ISPHeap.carved, 0x9_df52_0000)
        XCTAssertEqual(LogBuffer.address, 0x9_df51_c000)
        XCTAssertEqual(LogBuffer.region()?.size, 0x4000)
    }

    /// Carving happens once per boot however many trees are prepared, so a tree
    /// does not depend on how often it was asked for.
    func testCarvingTwiceChangesNothing() {
        adt().withADT { a in
            TopOfMemoryPlan.carveAll(adt: a)
            let ram = TopOfMemory.usableRAM?.size
            TopOfMemoryPlan.carveAll(adt: a)
            TopOfMemoryPlan.carveAll(adt: a)
            XCTAssertEqual(ISPHeap.carved, 0x9_df52_0000)
            XCTAssertEqual(LogBuffer.address, 0x9_df51_c000)
            XCTAssertEqual(TopOfMemory.usableRAM?.size, ram)
        }
    }

    /// With no ISP to carve for, the log is simply first — and the GPU's three
    /// still follow it, so the span shrinks by all four plus the one guard page.
    func testWithoutAnISPTheLogIsTheFirstCarving() {
        SyntheticADT("device-tree").withADT { TopOfMemoryPlan.carveAll(adt: $0) }
        XCTAssertNil(ISPHeap.carved)
        XCTAssertEqual(LogBuffer.address, Self.base + Self.size - 0x4000)
        let gpu = GPUInitDataRegions.hwDataASize + GPUInitDataRegions.hwDataBSize
            + GPUInitDataRegions.globalsSize
        XCTAssertEqual(gpu, 0x20000)
        XCTAssertEqual(TopOfMemory.usableRAM?.size,
                       Self.size - 0x4000 - gpu - TopOfMemory.page)
    }

    /// All five carvings, which is what m1n1 does on this machine — and the
    /// span that leaves is m1n1's own, to the byte. That equality is the whole
    /// of `/memory`: it was the last property to close.
    func testTheSpanAfterEveryCarving() {
        adt().withADT { TopOfMemoryPlan.carveAll(adt: $0) }
        XCTAssertEqual(TopOfMemory.usableRAM?.size, 0x1_dd48_0000)
        XCTAssertEqual(Self.base + 0x1_dd48_0000, 0x9_df4f_8000)
    }

    /// And where each of the GPU's three landed, which is where m1n1's did.
    func testTheGPUsThreeAreTheLastCarvings() {
        adt().withADT { TopOfMemoryPlan.carveAll(adt: $0) }
        XCTAssertEqual(GPUInitDataRegions.hwDataA, 0x9_df51_4000)
        XCTAssertEqual(GPUInitDataRegions.hwDataB, 0x9_df51_0000)
        XCTAssertEqual(GPUInitDataRegions.globals, 0x9_df4f_c000)
    }
}

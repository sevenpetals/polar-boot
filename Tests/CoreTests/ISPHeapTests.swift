// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// The ISP's heap. m1n1 reads the block's version register to pick the top of
/// its address space; the version is a constant per SoC, so the table here is
/// keyed on the chip and the arithmetic is testable without a machine — which
/// is the whole reason it is arranged that way.
final class ISPHeapTests: XCTestCase {
    private static let base: UInt64 = 0x8_0207_8000
    private static let size: UInt64 = 0x1_dd65_4000

    override func setUp() {
        TopOfMemory.start(base: Self.base, size: Self.size)
        ISPHeap.forget()
    }

    private func le64(_ v: UInt64) -> [UInt8] { (0..<8).map { UInt8((v >> (UInt64($0) * 8)) & 0xff) } }
    private func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (UInt32($0) * 8)) & 0xff) } }

    /// This machine's two ISP firmware segments, whose end is where the heap
    /// starts in the ISP's own address space.
    private func adt(chip: UInt32 = 0x8103, firmware: String = "iBoot-8422.141.2") -> SyntheticADT {
        let root = SyntheticADT("device-tree")
        let chosen = root.child("chosen")
        chosen.bytes("chip-id", le32(chip))
        chosen.string("firmware-version", firmware, padTo: 256)
        var ranges: [UInt8] = []
        ranges += le64(0x8_00b0_c000) + le64(0) + le64(0x8_00b0_c000) + le32(0xa2_4000) + le32(0)
        ranges += le64(0x8_01b5_0000) + le64(0xa2_4000) + le64(0xf_00a2_4000) + le32(0x43_0000) + le32(0)
        root.child("arm-io").child("isp").bytes("segment-ranges", ranges)
        return root
    }

    func testTheHeapIsWhatIsLeftOfTheISPsAddressSpace() {
        adt().withADT { a in
            // the segments end at 0xa24000 + 0x430000
            XCTAssertEqual(ISPHeap.iova(a), 0xe5_4000)
            guard let region = ISPHeap.region(a) else { return XCTFail("no region") }
            XCTAssertEqual(region.iova, 0xe5_4000)
            // ... and the window ends at 16 MB on this chip and firmware
            XCTAssertEqual(region.size, 0x100_0000 - 0xe5_4000)
            XCTAssertEqual(region.size, 0x1ac_000)
            // the memory comes off the top of RAM, where m1n1's also landed
            XCTAssertEqual(region.physical, 0x9_df52_0000)
        }
    }

    /// However many trees we prepare, the heap is carved once: a tree that
    /// depended on how often it had been asked for would be a bad tree.
    func testItIsCarvedOnlyOnce() {
        adt().withADT { a in
            let first = ISPHeap.region(a)?.physical
            let second = ISPHeap.region(a)?.physical
            let third = ISPHeap.region(a)?.physical
            XCTAssertEqual(first, 0x9_df52_0000)
            XCTAssertEqual(second, first)
            XCTAssertEqual(third, first)
            // and only one carving's worth of RAM went
            XCTAssertEqual(TopOfMemory.usableRAM?.size,
                           Self.size - 0x1ac_000 - TopOfMemory.page)
        }
    }

    func testAFirmwareOrChipWeHaveNoTableForGetsNoHeap() {
        adt(firmware: "iBoot-99999.1.1").withADT { XCTAssertNil(ISPHeap.region($0)) }
        ISPHeap.forget()
        adt(chip: 0x6000).withADT { XCTAssertNil(ISPHeap.region($0)) }
        // and nothing was carved on the way to finding that out
        XCTAssertEqual(TopOfMemory.usableRAM?.size, Self.size)
    }

    func testTheOlderFirmwareHasABiggerWindow() {
        XCTAssertEqual(ISPHeap.addressSpaceTop(chip: 0x8103, firmware: FDT.buf("12.3")), 0x180_0000)
        XCTAssertEqual(ISPHeap.addressSpaceTop(chip: 0x8103, firmware: FDT.buf("13.5")), 0x100_0000)
        XCTAssertNil(ISPHeap.addressSpaceTop(chip: 0x8103, firmware: FDT.buf("14.0")))
    }

    /// The version the machine is expected to report. m1n1 looks the table up by
    /// this; we check it instead, which is only possible because it is fixed per
    /// part.
    func testTheExpectedVersionIsPerChip() {
        XCTAssertEqual(ISPHeap.expectedVersion(chip: 0x8103), 0xb0090)
        XCTAssertNil(ISPHeap.expectedVersion(chip: 0x8112))
    }

    func testAnADTWithNoISPGetsNoHeap() {
        SyntheticADT("device-tree").withADT { XCTAssertNil(ISPHeap.region($0)) }
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class GranuleTests: XCTestCase {
    func testShifts() {
        XCTAssertEqual(Granule16K.pageSize, 0x4000)
        XCTAssertEqual(Granule16K.shift(level: 0), 47)
        XCTAssertEqual(Granule16K.shift(level: 1), 36)
        XCTAssertEqual(Granule16K.shift(level: 2), 25)
        XCTAssertEqual(Granule16K.shift(level: 3), 14)
        XCTAssertEqual(Granule16K.l2BlockSize, 32 << 20)
        XCTAssertEqual(Granule16K.entries, 2048)
    }

    func testIndexOfRAMBase() {
        // 0x4000_0000 on QEMU virt: L0[0] L1[0] L2[32] L3[0], as seen in the walk dump.
        let va = VirtualAddress(0x4000_0000)
        XCTAssertEqual(Granule16K.index(va, level: 0), 0)
        XCTAssertEqual(Granule16K.index(va, level: 1), 0)
        XCTAssertEqual(Granule16K.index(va, level: 2), 32)
        XCTAssertEqual(Granule16K.index(va, level: 3), 0)
    }

    func testIndexMasksTo11Bits() {
        let va = VirtualAddress(0xffff_ffff_ffff_ffff)
        for level in 1...3 { XCTAssertEqual(Granule16K.index(va, level: level), 2047) }
        XCTAssertEqual(Granule16K.index(va, level: 0), 2047)   // bits 57:47 before T0SZ trims them
        XCTAssertEqual(Granule16K.index(VirtualAddress(1 << 47), level: 0), 1)
    }

    func testStage2IPAAtLevel1() {
        // 40-bit IPA, root at level 1: 2 GB -> L1[0], L2[64]
        let ipa = VirtualAddress(0x8000_0000)
        XCTAssertEqual(Granule16K.index(ipa, level: 1), 0)
        XCTAssertEqual(Granule16K.index(ipa, level: 2), 64)
    }
}

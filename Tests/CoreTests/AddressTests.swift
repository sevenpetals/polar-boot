// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class AddressTests: XCTestCase {
    func testAlignment() {
        let a = PhysicalAddress(0x4000_1234)
        XCTAssertFalse(a.isAligned(to: 0x4000))
        XCTAssertEqual(a.alignedDown(to: 0x4000).raw, 0x4000_0000)
        XCTAssertEqual(a.alignedUp(to: 0x4000).raw, 0x4000_4000)
        XCTAssertTrue(PhysicalAddress(0x4000_4000).isAligned(to: 0x4000))
        XCTAssertEqual(PhysicalAddress(0x4000_4000).alignedUp(to: 0x4000).raw, 0x4000_4000)
    }

    func testArithmeticAndOrdering() {
        let base = VirtualAddress(0x1000)
        XCTAssertEqual((base + 0x10).raw, 0x1010)
        XCTAssertEqual((base - 0x10).raw, 0x0ff0)
        XCTAssertEqual(VirtualAddress(0x2000) - base, 0x1000)
        XCTAssertTrue(base < VirtualAddress(0x1001))
        XCTAssertEqual(base, VirtualAddress(0x1000))
    }

    func testIdentityConversionsAreExplicit() {
        let pa = PhysicalAddress(0x0900_0000)
        XCTAssertEqual(pa.identityVirtual.raw, pa.raw)
        XCTAssertEqual(pa.identityVirtual.identityPhysical, pa)
        XCTAssertEqual(IOVA(0x8000_0000).raw, 0x8000_0000)
    }
}

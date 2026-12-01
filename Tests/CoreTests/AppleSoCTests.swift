// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// The addresses the tree-less entry hardcodes per SoC, against the trees
/// they were read from: J313AP (t8103, verified on the desk) and J813AP
/// (t8142 device tree).
final class AppleSoCTests: XCTestCase {
    func testM1AndA16ShareTheirAddresses() {
        let m1 = AppleSoC.identify(0x6100_0230)          // Firestorm
        XCTAssertEqual(m1?.name.description, "t8103")
        XCTAssertEqual(m1?.uart0, 0x2_3520_0000)
        XCTAssertEqual(m1?.dockChannel, 0x2_3d12_8000)
        XCTAssertEqual(m1?.dramBase, 0x8_0000_0000)
        let a16 = AppleSoC.identify(0x6100_0410)         // Everest
        XCTAssertEqual(a16?.name.description, "t8120")
        XCTAssertEqual(a16?.uart0, m1?.uart0)
        XCTAssertEqual(a16?.dockChannel, m1?.dockChannel)
    }

    func testM5HasItsOwnWindow() {
        // J813AP: arm-io ranges 0x0 -> 0x210000000; uart0 reg 0x195200000,
        // dockchannel-uart reg 0x178128000.
        let m5 = AppleSoC.identify(0x6100_0631)          // Hidra P
        XCTAssertEqual(m5?.name.description, "t8142")
        XCTAssertEqual(m5?.uart0, 0x1_9520_0000 + 0x2_1000_0000)
        XCTAssertEqual(m5?.uart0, 0x3_a520_0000)
        XCTAssertEqual(m5?.dockChannel, 0x1_7812_8000 + 0x2_1000_0000)
        XCTAssertEqual(m5?.dockChannel, 0x3_8812_8000)
        // 0x800000000 is a PCIe window in that tree's arm-io ranges, not RAM.
        XCTAssertNil(m5?.dramBase)
        XCTAssertEqual(AppleSoC.identify(0x6100_0620)?.name.description, "t8142")
    }

    func testUnknownCoresGetTheFallbackNotNil() {
        // Blizzard (t8112) is a known core with no address entry.
        XCTAssertNil(AppleSoC.identify(0x6100_0320))
        XCTAssertNil(AppleSoC.identify(0x4100_0d0b))     // ARM
        XCTAssertEqual(AppleSoC.fallback.name.description, "t8103")
        XCTAssertNil(AppleSoC.named("t9999"))
        XCTAssertTrue(AppleSoC.sameString("t8142", "t8142"))
        XCTAssertFalse(AppleSoC.sameString("t8142", "t8143"))
        XCTAssertFalse(AppleSoC.sameString("t8142", "t81420"))
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class AppleCoresTests: XCTestCase {
    func testIdentifiesTheTwoMachinesOnTheDesk() {
        // MIDR: implementer 0x61 in [31:24], part in [15:4].
        let firestorm: UInt64 = 0x6100_0230
        let everest: UInt64 = 0x6100_0410
        XCTAssertEqual(AppleCore.identify(firestorm)?.soc.description, "t8103")
        XCTAssertEqual(AppleCore.identify(firestorm)?.name.description, "Firestorm")
        XCTAssertEqual(AppleCore.identify(everest)?.soc.description, "t8120")
        XCTAssertEqual(AppleCore.identify(everest)?.name.description, "Everest")
        XCTAssertEqual(AppleCore.identify(0x6100_0400)?.name.description, "Sawtooth")
        XCTAssertEqual(AppleCore.identify(0x6100_0400)?.efficiency, true)
    }

    func testIdentifiesTheM5() {
        // xnu-12377.41 cpuid.h: CPU_PART_ECORE_HIDRA 0x62, CPU_PART_PCORE_HIDRA 0x63 (H17G).
        XCTAssertEqual(AppleCore.identify(0x6100_0620)?.soc.description, "t8142")
        XCTAssertEqual(AppleCore.identify(0x6100_0620)?.efficiency, true)
        XCTAssertEqual(AppleCore.identify(0x6100_0631)?.soc.description, "t8142")
        XCTAssertEqual(AppleCore.identify(0x6100_0631)?.efficiency, false)
    }

    func testRefusesOtherImplementersAndUnknownParts() {
        XCTAssertNil(AppleCore.identify(0x4100_0230))          // ARM
        XCTAssertNil(AppleCore.identify(0x6100_0ff0))          // not in the table
        XCTAssertTrue(AppleCore.isApple(0x6100_0230))
        XCTAssertFalse(AppleCore.isApple(0x4100_0230))
    }
}

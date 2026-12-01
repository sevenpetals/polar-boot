// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class ASCLayoutTests: XCTestCase {
    /// Verified ASC mailbox block addresses on Apple t8152 (M6).
    func testMessageBoxAddresses() {
        // SMC: none of the msgbox-* properties — own aperture, +0x10000, slot 0.
        XCTAssertEqual(ASCLayout.messageBox(reg2: 0x3_0c70_0000, usingPostOffice: false, usingAlias: false, number: 0),
                       0x3_0c71_0080)
        // DCP: the PostOffice's alias view, slot 5.
        XCTAssertEqual(ASCLayout.messageBox(reg2: 0x3_1602_0000, usingPostOffice: true, usingAlias: true, number: 5),
                       0x3_1602_0500)
        // ANS: the PostOffice without the alias, slot 3.
        XCTAssertEqual(ASCLayout.messageBox(reg2: 0x3_1600_0000, usingPostOffice: true, usingAlias: false, number: 3),
                       0x3_1601_0300)
    }

    func testStatusFields() {
        let idle: UInt32 = 0x0008_0800          // live, every block
        XCTAssertEqual(ASCLayout.waiting(idle), 0)
        XCTAssertEqual(ASCLayout.transmitFree(idle), 8)
        XCTAssertEqual(ASCLayout.depth(idle), 8)
        XCTAssertEqual(ASCLayout.waiting(0x0008_0801), 1)    // one message for us
    }
}

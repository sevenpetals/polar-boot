// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// The window layouts, pinned with the addresses read out of each tree.
final class USBLayoutTests: XCTestCase {
    func testJ813IsATC() {
        // t8142 usb-drd0: dwc3 0x402280000, atc-phy0 reg[0], usb-drd0 reg[3].
        XCTAssertEqual(USBLayout.classify(dwc3: 0x4_0228_0000, usb2phy: 0x4_02a9_0000, pipe: 0x4_02a8_4000), .atc)
    }

    func testM6IsCompact() {
        // t8152 J873g, both ports.
        XCTAssertEqual(USBLayout.classify(dwc3: 0x4_0243_0000, usb2phy: 0x4_0241_8000, pipe: 0x4_0241_4000), .compact)
        XCTAssertEqual(USBLayout.classify(dwc3: 0x4_0a43_0000, usb2phy: 0x4_0a41_8000, pipe: 0x4_0a41_4000), .compact)
    }

    func testUnknownIsRefused() {
        XCTAssertNil(USBLayout.classify(dwc3: 0x4_0243_0000, usb2phy: 0x4_0241_8000, pipe: 0x4_0280_4000))
        XCTAssertNil(USBLayout.classify(dwc3: 0, usb2phy: 0, pipe: 0))
    }

    func testOnlyATCHasACIOCore() {
        XCTAssertTrue(USBLayout.atc.hasACIOCore)
        XCTAssertFalse(USBLayout.compact.hasACIOCore)
    }

    func testPMGR2DomainNames() {
        let names = USBLayout.pmgr2Domains.map { String(decoding: USBLayout.domainName($0, port: 1), as: UTF8.self) }
        XCTAssertEqual(names, ["ATC1_USB_AON", "ATC1_USB"])
    }
}

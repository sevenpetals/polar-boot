// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// The AIC v2 register map, sized the way m1n1's `aic23_init` sizes it, must
/// land where the t8120 kext (`AppleInterruptControllerV2`) hardcodes its
/// banks: MASK_SET 0x6400, MASK_CLR 0x6600, HW_STATE 0x6800, die stride
/// 0x4a00. That is with banks for 4096 interrupts.
final class AICLayoutTests: XCTestCase {
    let t8120 = AIC2Layout(maxIRQ: 4096)

    func testBanksMatchTheKext() {
        XCTAssertEqual(t8120.softwareSet, 0x6000)
        XCTAssertEqual(t8120.softwareClear, 0x6200)
        XCTAssertEqual(t8120.maskSet, 0x6400)
        XCTAssertEqual(t8120.maskClear, 0x6600)
        XCTAssertEqual(t8120.hardwareState, 0x6800)
        XCTAssertEqual(t8120.dieStride, 0x4a00)
    }

    func testBitmapAddressing() {
        // The kext: offset = die * 0x4a00 + (lane >> 5) * 4 + BASE, value = 1 << (lane & 31).
        let uart: UInt32 = 644                                  // uart0 on d38ap
        let (off, bit) = t8120.bitmap(t8120.maskClear, uart)
        XCTAssertEqual(off, 0x6600 + (644 >> 5) * 4)
        XCTAssertEqual(bit, 1 << (644 & 31))
        // Second die: same lane, one stride further.
        let (off2, bit2) = t8120.bitmap(t8120.maskSet, 4096 + 33)
        XCTAssertEqual(off2, 0x6400 + 0x4a00 + 4)
        XCTAssertEqual(bit2, 2)
        XCTAssertEqual(t8120.irqConfig(4096 + 3), 0x2000 + 0x4a00 + 12)
    }

    func testCapabilityDecoding() {
        // CAP0: 0x0nn0_0xxx — last die in [27:24], interrupts in [15:0].
        XCTAssertEqual(AIC2Layout.interruptCount(cap0: 0x0000_0a10), 0xa10)
        XCTAssertEqual(AIC2Layout.dieCount(cap0: 0x0000_0a10), 1)
        XCTAssertEqual(AIC2Layout.dieCount(cap0: 0x0100_0a10), 2)
        XCTAssertEqual(AIC2Layout.maxIRQ(maxnumirq: 0x0100_1000), 4096)
        XCTAssertEqual(AIC2Layout.maxDie(maxnumirq: 0x0100_1000), 1)
        XCTAssertEqual(AIC2Layout.cap0, 0x004)
        XCTAssertEqual(AIC2Layout.maxnumirq, 0x00c)
        XCTAssertEqual(AIC2Layout.config, 0x014)
    }

    func testEventDecodingNarrowsOnV2() {
        // die 2, type 1 (hardware), number 0x284, with junk above every field.
        let raw: UInt32 = 0x0201_0284 | 0x80f8_f800
        let v1 = AICEvent(raw: raw, version: .v1)
        let v2 = AICEvent(raw: raw, version: .v2)
        XCTAssertEqual(v2.die, 2)
        XCTAssertEqual(v2.type, 1)
        XCTAssertEqual(v2.number, 0x284)
        XCTAssertTrue(v2.isHardware)
        // The v1 masks would read the junk.
        XCTAssertEqual(v1.number, 0xfa84)
        XCTAssertNotEqual(v1.die, 2)
        XCTAssertTrue(AICEvent(raw: 0, version: .v2).isEmpty)
        // A plain v1 word decodes as before.
        let plain = AICEvent(raw: 0x0001_025d, version: .v1)
        XCTAssertEqual(plain.number, 605)
        XCTAssertTrue(plain.isHardware)
    }

    /// t8142 is `aic,3`: the tree says `extint-baseaddress` 0x10000 and every
    /// stride 0x4a00 (`extintrcfg-stride`, `intmaskset-stride`,
    /// `intmaskclear-stride`). The derived stride must equal the tree's — that
    /// is the check that v3 really is v2's shape with a movable base.
    func testV3IsV2WithTheBaseFromTheTree() {
        let t8142 = AIC2Layout(maxIRQ: 4096, configBase: 0x10000)
        XCTAssertEqual(t8142.dieStride, 0x4a00)
        XCTAssertEqual(t8142.softwareSet, 0x14000)
        XCTAssertEqual(t8142.maskSet, 0x14400)
        XCTAssertEqual(t8142.maskClear, 0x14600)
        XCTAssertEqual(t8142.hardwareState, 0x14800)
        XCTAssertEqual(t8142.irqConfig(1231), 0x10000 + 4 * 1231)     // uart0 on j813ap
        let (off, bit) = t8142.bitmap(t8142.maskClear, 1231)
        XCTAssertEqual(off, 0x14600 + (1231 >> 5) * 4)
        XCTAssertEqual(bit, 1 << (1231 & 31))
        // A stride the tree insists on wins over the arithmetic.
        let odd = AIC2Layout(maxIRQ: 4096, configBase: 0x10000, dieStride: 0x5000)
        XCTAssertEqual(odd.dieStride, 0x5000)
        XCTAssertEqual(odd.bitmap(odd.maskSet, 4096 + 33).offset, 0x14400 + 0x5000 + 4)
        // The default is still v2's.
        XCTAssertEqual(AIC2Layout(maxIRQ: 4096), t8120)
        XCTAssertEqual(t8120.configBase, 0x2000)
        // v3 decodes an event word exactly as v2 does.
        let raw: UInt32 = 0x0001_04cf | 0x80f8_f800
        XCTAssertEqual(AICEvent(raw: raw, version: .v3).number, 0x4cf)
        XCTAssertTrue(AICEvent(raw: raw, version: .v3).isHardware)
        XCTAssertTrue(AICVersion.v3.isSized)
        XCTAssertFalse(AICVersion.v1.isSized)
    }

    func testV1MapIsFixed() {
        XCTAssertEqual(AIC1Layout.event, 0x2004)
        XCTAssertEqual(AIC1Layout.maskClear, 0x4180)
        let (off, bit) = AIC1Layout.bitmap(AIC1Layout.maskSet, 605)
        XCTAssertEqual(off, 0x4100 + (605 >> 5) * 4)
        XCTAssertEqual(bit, 1 << (605 & 31))
    }
}

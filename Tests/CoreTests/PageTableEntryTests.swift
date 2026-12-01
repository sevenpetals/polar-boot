// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class PageTableEntryTests: XCTestCase {
    func testTableEntry() {
        let e = PageTableEntry.table(PhysicalAddress(0x4002_c000))
        XCTAssertEqual(e.raw, 0x4002_c003)                 // matches the walk dump
        XCTAssertTrue(e.isValid); XCTAssertTrue(e.isTable); XCTAssertFalse(e.isBlock)
        XCTAssertEqual(e.outputAddress.raw, 0x4002_c000)
    }

    func testStage1PageNormalRWX() {
        let e = PageTableEntry.page(PhysicalAddress(0x4000_0000), .normalRWX)
        XCTAssertEqual(e.raw, 0x4000_0703)                 // valid|page|AttrIdx0|SH inner|AF, no XN, no EL0
        XCTAssertTrue(e.isPage)
        XCTAssertEqual(e.memoryType, .normal)
        XCTAssertTrue(e.isWritable); XCTAssertTrue(e.isExecutable)
    }

    func testStage1DeviceBlockIsXNAndNotShareable() {
        let e = PageTableEntry.block(PhysicalAddress(0x0900_0000), .device)
        XCTAssertTrue(e.isBlock)
        XCTAssertEqual(e.raw & 0x3, 0x1)                    // block descriptor
        XCTAssertEqual(e.memoryType, .device)
        XCTAssertEqual((e.raw >> 8) & 0x3, 0)               // SH not set for device
        XCTAssertFalse(e.isExecutable)
        XCTAssertEqual(e.raw & PageTableEntry.addressMask, 0x0900_0000)
    }

    func testReadOnlyAndEL0Bits() {
        let ro = PageTableEntry.page(PhysicalAddress(0), .normalRO)
        XCTAssertFalse(ro.isWritable)
        XCTAssertEqual(ro.raw & (1 << 6), 0)                // AP[1] off unless userAccessible
        var attrs = MemoryAttributes.normalRW; attrs.userAccessible = true
        XCTAssertEqual(PageTableEntry.page(PhysicalAddress(0), attrs).raw & (1 << 6), 1 << 6)
    }

    func testAddressMaskDropsLowAndHighBits() {
        let e = PageTableEntry.page(PhysicalAddress(0xffff_ffff_ffff_ffff), .normalRW)
        XCTAssertEqual(e.outputAddress.raw, 0x0000_ffff_ffff_c000)
    }

    func testStage2Encoding() {
        let rw = PageTableEntry.stage2Page(PhysicalAddress(0x8000_0000), .normalRW)
        XCTAssertEqual((rw.raw >> 2) & 0xf, 0b1111)         // MemAttr normal WB
        XCTAssertEqual((rw.raw >> 6) & 0x3, 0b11)           // S2AP RW
        XCTAssertEqual((rw.raw >> 8) & 0x3, 0b11)           // SH inner
        XCTAssertTrue(rw.isStage2Writable); XCTAssertEqual(rw.stage2MemoryType, .normal)
        XCTAssertNotEqual(rw.raw & (1 << 54), 0)            // XN (not executable)
        XCTAssertEqual(rw.raw & 0x3, 0x3)                   // page

        let dev = PageTableEntry.stage2Block(PhysicalAddress(0), .device)
        XCTAssertEqual((dev.raw >> 2) & 0xf, 0b0000)
        XCTAssertEqual(dev.stage2MemoryType, .device)
        XCTAssertEqual(dev.raw & 0x3, 0x1)                  // block

        let ro = PageTableEntry.stage2Page(PhysicalAddress(0), .normalRO)
        XCTAssertEqual((ro.raw >> 6) & 0x3, 0b01)
        XCTAssertFalse(ro.isStage2Writable)
        let x = PageTableEntry.stage2Block(PhysicalAddress(0), .normalRWX)
        XCTAssertEqual(x.raw & (1 << 54), 0)
    }

    func testMAIRAttributes() {
        XCTAssertEqual(MemoryType.normal.mairAttr, 0xff)
        XCTAssertEqual(MemoryType.device.mairAttr, 0x00)
        XCTAssertEqual(MemoryType.deviceGRE.mairAttr, 0x04)
        XCTAssertEqual(MemoryType.normalNC.mairAttr, 0x44)
    }
}

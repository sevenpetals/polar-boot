// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// The DART's register map and table arithmetic, checked against the numbers
/// m1n1 (src/dart.c, proxyclient dart8110.py) and the t8120 kext were read
/// with. The driver itself needs the machine; these are the parts it trusts.
final class DARTLayoutTests: XCTestCase {
    func testT8110RegisterMapIsTheRedesign() {
        let k = DARTKind.t8110
        XCTAssertEqual(k.tcrOffset, 0x1000)
        XCTAssertEqual(k.ttbrOffset, 0x1400)
        XCTAssertEqual(k.ttbrCount, 1)
        XCTAssertEqual(k.errorOffset, 0x100)
        XCTAssertEqual(k.lockOffset, 0x200)
        XCTAssertEqual(k.lockBit, 1)
        XCTAssertEqual(k.translateEnableBit, 1)
        XCTAssertEqual(k.bypassBit, 1 << 1)
        XCTAssertEqual(k.fourLevelsBit, 1 << 3)
        XCTAssertEqual(k.streamCount, 256)
        XCTAssertEqual(DARTKind.tlbOperationOffset, 0x80)
        XCTAssertEqual(DARTKind.tlbFlushStream(0x2a), 0x12a)       // OP=1 flush SID, STREAM=0x2a
        XCTAssertEqual(DARTKind.enableStreamsOffset(0), 0xc00)
        XCTAssertEqual(DARTKind.enableStreamsOffset(37), 0xc04)
        XCTAssertEqual(DARTKind.disableStreamsOffset(200), 0xc38)
    }

    func testGen3SharesT8110ExceptTLBAperture() {
        let g = DARTKind.gen3
        let t = DARTKind.t8110
        // gen3 (t8152/M6) is the t8110 register map, field for field — confirmed
        // live on dart-disp0/dart-sio.
        XCTAssertTrue(g.redesigned)
        XCTAssertEqual(g.tcrOffset, t.tcrOffset)
        XCTAssertEqual(g.ttbrOffset, t.ttbrOffset)
        XCTAssertEqual(g.ttbrCount, t.ttbrCount)
        XCTAssertEqual(g.ttbrValidBit, t.ttbrValidBit)
        XCTAssertEqual(g.ttbrAddressMask, t.ttbrAddressMask)
        XCTAssertEqual(g.errorOffset, t.errorOffset)
        XCTAssertEqual(g.lockOffset, t.lockOffset)
        XCTAssertEqual(g.lockBit, t.lockBit)
        XCTAssertEqual(g.translateEnableBit, t.translateEnableBit)
        XCTAssertEqual(g.bypassBit, t.bypassBit)
        XCTAssertEqual(g.bypassDAPFBit, t.bypassDAPFBit)
        XCTAssertEqual(g.fourLevelsBit, t.fourLevelsBit)
        XCTAssertEqual(g.streamCount, t.streamCount)
        XCTAssertEqual(g.pteAddressMask, t.pteAddressMask)
        XCTAssertEqual(g.pteAddressShift, t.pteAddressShift)
        // The one difference: TLB invalidation is a per-stream aperture at 0x700,
        // not the single op register at 0x80 (which stays for t8110).
        XCTAssertEqual(DARTKind.tlbiApertureOffset, 0x700)
        XCTAssertEqual(DARTKind.tlbiApertureStream(0), 0x700)
        XCTAssertEqual(DARTKind.tlbiApertureStream(3), 0x70c)
        XCTAssertEqual(DARTKind.tlbOperationOffset, 0x80)
    }

    func testT8020RegisterMapIsUnchanged() {
        let k = DARTKind.t8020
        XCTAssertEqual(k.tcrOffset, 0x100)
        XCTAssertEqual(k.ttbrOffset, 0x200)
        XCTAssertEqual(k.ttbrCount, 4)
        XCTAssertEqual(k.errorOffset, 0x40)
        XCTAssertEqual(k.errorAddressLow, 0x50)
        XCTAssertEqual(k.lockOffset, 0x60)
        XCTAssertEqual(k.lockBit, 1 << 15)
        XCTAssertEqual(k.translateEnableBit, 1 << 7)
        XCTAssertEqual(k.fourLevelsBit, 0)
        XCTAssertEqual(DARTKind.t6000.streamCount, 32)
    }

    func testTTBREncoding() {
        // t8110: VALID bit 0, ADDR [29:2] = PA >> 14 — i.e. the word is PA >> 12
        // with bit 0 set (m1n1: FIELD_PREP(GENMASK(29, 2), pa >> 14)).
        let t = DARTKind.t8110
        let pa: UInt64 = 0x8_1234_c000
        let word = t.ttbrValue(for: pa)
        XCTAssertEqual(word, 1 | UInt32(pa >> 12))
        XCTAssertEqual(word, 1 | (UInt32(pa >> 14) << 2))
        XCTAssertEqual((UInt64(word) << 12) & ~UInt64(0x3fff), pa)    // 16 KiB-aligned TTBR decode
        XCTAssertEqual(t.ttbrTable(word), pa)
        XCTAssertNil(t.ttbrTable(word & ~1))
        // t8020: VALID bit 31, address >> 12.
        let m = DARTKind.t8020
        let w = m.ttbrValue(for: pa)
        XCTAssertEqual(w, (1 << 31) | UInt32(pa >> 12))
        XCTAssertEqual(m.ttbrTable(w), pa)
    }

    func testDescriptorEncoding() {
        let pa: UInt64 = 0x8_0004_8000
        // t8020: OFFSET [39:14] holds the page address in place. Leaf is
        // VALID | SP_END 0xfff | DISABLE_SP (bit 1); a table entry is VALID only.
        XCTAssertEqual(DARTKind.t8020.leafEntry(for: pa), pa | (0xfff << 40) | 2 | 1)
        XCTAssertEqual(DARTKind.t8020.tableEntry(for: pa), pa | 1)
        XCTAssertEqual(DARTKind.t8020.next(pa | (0xfff << 40) | 2 | 1), pa)
        // t6000/t8110: OFFSET [39:10] holds PA >> 14 at bit 10, i.e. PA >> 4
        // (m1n1 FIELD_PREP(DART_T6000_PTE_OFFSET, paddr >> DART_PTE_OFFSET_SHIFT);
        // dart8110.py PTE.OFFSET = 37, 10). No DISABLE_SP bit.
        XCTAssertEqual(DARTKind.t8110.leafEntry(for: pa), (pa >> 4) | (0xfff << 40) | 1)
        XCTAssertEqual(DARTKind.t6000.leafEntry(for: pa), (pa >> 4) | (0xfff << 40) | 1)
        XCTAssertEqual(DARTKind.t8110.tableEntry(for: pa), (pa >> 4) | 1)
        XCTAssertEqual(DARTKind.t8110.next((pa >> 4) | (0xfff << 40) | 1), pa)
        XCTAssertEqual(DARTKind.t8110.next(DARTKind.t8110.tableEntry(for: pa)), pa)
        XCTAssertTrue(DARTKind.isValid(pa | 1))
        XCTAssertFalse(DARTKind.isValid(pa))
    }

    func testT8110EntriesReachRAMAbove40Bits() {
        // The J813 (M5) has RAM from 0x10000000000. On 2026-09-22 the in-place
        // encoding turned the L2 table at 0x10005108000 into the entry
        // 0x5108001 — bit 40 gone — and the walk dereferenced 0x5108000
        // With the shift the entry is 0x1000510800 | 1.
        let table: UInt64 = 0x100_0510_8000
        let entry = DARTKind.t8110.tableEntry(for: table)
        XCTAssertEqual(entry, 0x10_0051_0800 | 1)
        XCTAssertEqual(DARTKind.t8110.next(entry), table)
        // The top of a 16 GB J813 (0x103dc600000) and the last page a 44-bit
        // field can name both round-trip; t8020's 40-bit field cannot hold either.
        for pa in [UInt64(0x103_dc60_0000 - 0x4000), UInt64(0xfff_ffff_c000)] {
            XCTAssertEqual(DARTKind.t8110.next(DARTKind.t8110.leafEntry(for: pa)), pa)
            XCTAssertNotEqual(DARTKind.t8020.next(DARTKind.t8020.leafEntry(for: pa)), pa)
        }
        // Leaf flags stay above the address field, whatever the address.
        XCTAssertEqual(DARTKind.t8110.leafEntry(for: table) >> 40, 0xfff)
    }

    func testIOVASplitsAtTheDocumentedBits() {
        // dart-disp0 on t8120: vm-base 2^40, which only the top table can reach.
        let iova: UInt64 = 0x100_0000_0000 + (5 << 25) + (7 << 14) + 0x123
        XCTAssertEqual(DARTTables.topIndex(iova), 16)             // [46:36]
        XCTAssertEqual(DARTTables.ttbrIndex(iova), 0)             // [39:36] — a t8020 would see TTBR 0
        XCTAssertEqual(DARTTables.level1Index(iova), 5)
        XCTAssertEqual(DARTTables.level2Index(iova), 7)
        XCTAssertEqual(DARTTables.iova(top: 16, level1: 5, level2: 7), iova & ~0x3fff)
        XCTAssertEqual(DARTTables.topIndex(0x7fff_ffff_ffff), 0x7ff)
        XCTAssertEqual(DARTTables.ttbrIndex(0xff_ffff_ffff), 0xf)
        XCTAssertEqual(DARTTables.entriesPerTable, 2048)
        XCTAssertEqual(DARTTables.pageSize, 0x4000)
    }

    func testIOVAWidthPerShape() {
        XCTAssertEqual(DARTTables.iovaBits(kind: .t8020, fourLevels: false), 40)
        XCTAssertEqual(DARTTables.iovaBits(kind: .t8110, fourLevels: false), 36)
        XCTAssertEqual(DARTTables.iovaBits(kind: .t8110, fourLevels: true), 47)
        // What t8120's trees ask for needs the extra level.
        XCTAssertGreaterThan(UInt64(0x100_0000_0000), UInt64(1) << 36)
        XCTAssertLessThan(UInt64(0x100_0000_0000) + 0x300_0000_0000, UInt64(1) << 47)
    }
}

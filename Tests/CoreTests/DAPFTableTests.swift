// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class DAPFTableTests: XCTestCase {
    private func row(stride: Int = 52, start: UInt64 = 0x38828c000,
                     end: UInt64 = 0x38828c06f) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: stride)
        for (offset, value) in [(0, start), (8, end), (16, UInt64(1))] {
            for i in 0..<8 { b[offset + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
        }
        b[49] = 3; b[50] = 1
        return b
    }
    private func table(_ bytes: [UInt8], size: UInt64 = 0x4000,
                       _ body: (DAPFTable?) -> Void) {
        let root = SyntheticADT("device-tree")
        root.bytes("rows", bytes)
        root.withADT { adt in body(DAPFTable(adt.property(adt.root, "rows")!, windowSize: size)) }
    }
    func testPackedAndPaddedRowsKeep64BitAddresses() {
        for stride in [52, 56] {
            table(row(stride: stride) + row(stride: stride, start: 0x390eec000, end: 0x390eee000)) { t in
                XCTAssertEqual(t?.count, 2)
                let e = t!.entry(1)
                XCTAssertEqual(e.control, 0x31)
                XCTAssertEqual(e.permissions, 1)
                XCTAssertTrue(e.matches(start: 0x390eec000, end: 0x390eee003,
                                         control: 0x31, flags: 0, permissions: 1))
                XCTAssertFalse(e.matches(start: 0x390eec000, end: 0x390eef003,
                                          control: 0x31, flags: 0, permissions: 1))
            }
        }
    }
    func testRejectsMalformedTableBeforeAnyHardwareAccess() {
        for b in [[], Array(row().dropLast()), row() + row(start: 0x1000, end: 0xfff),
                  row(start: 3, end: 8)] {
            table(b) { XCTAssertNil($0) }
        }
        table(row() + row(), size: 0x40) { XCTAssertNil($0) }
        var invalid = row(); invalid[49] = 0x10
        table(invalid) { XCTAssertNil($0) }
    }
}

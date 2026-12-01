// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class ParseTests: XCTestCase {
    private func parse(_ s: String) -> UInt64? {
        var bytes = Array(s.utf8)
        return bytes.withUnsafeMutableBufferPointer { parseNumber(UnsafeBufferPointer($0)) }
    }

    func testDecimalAndHex() {
        XCTAssertEqual(parse("0"), 0)
        XCTAssertEqual(parse("42"), 42)
        XCTAssertEqual(parse("0x40000000"), 0x4000_0000)
        XCTAssertEqual(parse("0XdeadBEEF"), 0xdead_beef)
        XCTAssertEqual(parse("0x4000_0000"), 0x4000_0000)
        XCTAssertEqual(parse("0xffffffffffffffff"), UInt64.max)
    }

    func testRejectsJunk() {
        XCTAssertNil(parse(""))
        XCTAssertNil(parse("0x"))
        XCTAssertNil(parse("_"))
        XCTAssertNil(parse("12a"))
        XCTAssertNil(parse("0xg"))
        XCTAssertNil(parse("-1"))
        XCTAssertNil(parse("0x10000000000000000"))        // overflow
        XCTAssertNil(parse("18446744073709551616"))       // 2^64
    }
}

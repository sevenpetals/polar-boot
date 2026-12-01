// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class CRC32Tests: XCTestCase {
    private func crc(_ s: String) -> UInt32 {
        Array(s.utf8).withUnsafeBufferPointer { CRC32.of($0) }
    }
    func testKnownVectors() {
        XCTAssertEqual(crc(""), 0x0000_0000)
        XCTAssertEqual(crc("123456789"), 0xcbf4_3926)
        XCTAssertEqual(crc("The quick brown fox jumps over the lazy dog"), 0x414f_a339)
    }
    func testIncrementalMatchesOneShot() {
        var c = CRC32()
        for b in "123456789".utf8 { c.update(b) }
        XCTAssertEqual(c.value, 0xcbf4_3926)
    }
}

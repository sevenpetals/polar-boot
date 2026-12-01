// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class NameBufferTests: XCTestCase {
    private func text(_ n: NameBuffer) -> String {
        n.withBuffer { String(decoding: $0, as: UTF8.self) }
    }

    func testTheNamesTheLoaderHasToInvent() {
        var n = NameBuffer("asc-firmware@")
        n.appendHex(0x801b50000)
        XCTAssertEqual(text(n), "asc-firmware@801b50000")

        var fb = NameBuffer("framebuffer@")
        fb.appendHex(0x9_e262_c000)
        XCTAssertEqual(text(fb), "framebuffer@9e262c000")

        var core = NameBuffer("core")
        core.appendDecimal(3)
        XCTAssertEqual(text(core), "core3")

        var region = NameBuffer("region")
        region.appendDecimal(57)
        region.append("@")
        region.appendHex(0x9_e544_c000)
        XCTAssertEqual(text(region), "region57@9e544c000")
    }

    func testZeroAndWidth() {
        var z = NameBuffer(); z.appendHex(0)
        XCTAssertEqual(text(z), "0")
        var d = NameBuffer(); d.appendDecimal(0)
        XCTAssertEqual(text(d), "0")
        var big = NameBuffer(); big.appendHex(UInt64.max)
        XCTAssertEqual(text(big), "ffffffffffffffff")
        var dec = NameBuffer(); dec.appendDecimal(1_234_567_890)
        XCTAssertEqual(text(dec), "1234567890")
    }

    func testTruncationIsVisibleAndSafe() {
        var n = NameBuffer()
        for _ in 0..<20 { n.append("abcde") }          // 100 bytes into 64
        XCTAssertTrue(n.isTruncated)
        XCTAssertEqual(n.count, NameBuffer.capacity)
        XCTAssertEqual(text(n).count, NameBuffer.capacity)
        var fits = NameBuffer("short")
        XCTAssertFalse(fits.isTruncated)
        fits.appendHex(0xff)
        XCTAssertEqual(text(fits), "shortff")
    }

    func testAppendingRuntimeBytes() {
        var n = NameBuffer()
        let bytes = Array("dcp_data@".utf8)
        bytes.withUnsafeBufferPointer { n.append($0) }
        n.appendHex(0x9_e644_c000)
        XCTAssertEqual(text(n), "dcp_data@9e644c000")
    }
}

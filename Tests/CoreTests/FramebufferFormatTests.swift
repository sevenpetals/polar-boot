// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class FramebufferFormatTests: XCTestCase {
    let thirty: UInt64 = 0x1001e          // what this machine reports
    let thirtyTwo: UInt64 = 32

    func testDepthFields() {
        XCTAssertEqual(FramebufferFormat.bitsPerPixel(thirty), 30)
        XCTAssertTrue(FramebufferFormat.isHiDPI(thirty))
        XCTAssertEqual(FramebufferFormat.bitsPerPixel(thirtyTwo), 32)
        XCTAssertFalse(FramebufferFormat.isHiDPI(thirtyTwo))
    }

    func testThirtyBitChannelPositions() {
        // Only the top eight bits of each ten-bit channel are filled, so
        // white leaves the low two bits of every channel clear.
        XCTAssertEqual(FramebufferFormat.pack(rgb: 0xffffff, depth: thirty), 0x3fcf_f3fc)
        XCTAssertEqual(FramebufferFormat.pack(rgb: 0xff0000, depth: thirty), 0xff << 22)
        XCTAssertEqual(FramebufferFormat.pack(rgb: 0x00ff00, depth: thirty), 0xff << 12)
        XCTAssertEqual(FramebufferFormat.pack(rgb: 0x0000ff, depth: thirty), 0xff << 2)
        XCTAssertEqual(FramebufferFormat.pack(rgb: 0x000000, depth: thirty), 0)
        // The daemon's red, #d10000.
        XCTAssertEqual(FramebufferFormat.pack(rgb: 0xd10000, depth: thirty), 0xd1 << 22)
    }

    func testThirtyTwoBitKeepsTheByteLayout() {
        XCTAssertEqual(FramebufferFormat.pack(rgb: 0x123456, depth: thirtyTwo), 0x123456)
        XCTAssertEqual(FramebufferFormat.pack(rgb: 0xffffff, depth: thirtyTwo), 0xffffff)
    }

    func testRoundTrip() {
        for depth in [thirty, thirtyTwo] {
            for colour: UInt32 in [0x000000, 0xffffff, 0xd10000, 0x123456, 0x00ff80] {
                let word = FramebufferFormat.pack(rgb: colour, depth: depth)
                let back = FramebufferFormat.unpack(word, depth: depth)
                XCTAssertEqual(UInt32(back.red) << 16 | UInt32(back.green) << 8 | UInt32(back.blue),
                               colour, "depth \(depth)")
            }
        }
    }

    func testPremultipliedOver() {
        // Fully transparent leaves the destination alone.
        var out = FramebufferFormat.over(sourceRed: 0, sourceGreen: 0, sourceBlue: 0, alpha: 0,
                                         destinationRed: 10, destinationGreen: 20, destinationBlue: 30)
        XCTAssertEqual(out.red, 10); XCTAssertEqual(out.green, 20); XCTAssertEqual(out.blue, 30)

        // Fully opaque replaces it.
        out = FramebufferFormat.over(sourceRed: 200, sourceGreen: 100, sourceBlue: 50, alpha: 255,
                                     destinationRed: 10, destinationGreen: 20, destinationBlue: 30)
        XCTAssertEqual(out.red, 200); XCTAssertEqual(out.green, 100); XCTAssertEqual(out.blue, 50)

        // Half coverage of white over black: the source is premultiplied, so
        // it already carries 128, and the destination contributes nothing.
        out = FramebufferFormat.over(sourceRed: 128, sourceGreen: 128, sourceBlue: 128, alpha: 128,
                                     destinationRed: 0, destinationGreen: 0, destinationBlue: 0)
        XCTAssertEqual(out.red, 128)

        // Half coverage over white keeps the rest of the white.
        out = FramebufferFormat.over(sourceRed: 0, sourceGreen: 0, sourceBlue: 0, alpha: 128,
                                     destinationRed: 255, destinationGreen: 255, destinationBlue: 255)
        XCTAssertEqual(out.red, 127)
        XCTAssertEqual(out.green, 127)
    }

    func testOverDoesNotOverflow() {
        let out = FramebufferFormat.over(sourceRed: 255, sourceGreen: 255, sourceBlue: 255, alpha: 1,
                                         destinationRed: 255, destinationGreen: 255, destinationBlue: 255)
        XCTAssertEqual(out.red, 255)
    }
}

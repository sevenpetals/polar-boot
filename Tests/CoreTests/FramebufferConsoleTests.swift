// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class FramebufferConsoleTests: XCTestCase {
    // 64x48 pixels, 8x16 cells: 8 columns, 3 lines. Stride padded to 72.
    private let w = 64, h = 48, stride = 72
    private var buf: UnsafeMutablePointer<UInt32>!
    nonisolated(unsafe) private static var flushed = 0

    override func setUp() {
        buf = .allocate(capacity: stride * h)
        buf.initialize(repeating: 0x1234_5678, count: stride * h)
        Self.flushed = 0
        FramebufferConsole.attach(address: UInt64(UInt(bitPattern: buf)), width: w, height: h,
                                  strideBytes: stride * 4, flush: { _, n in FramebufferConsole_flushed(n) })
    }

    override func tearDown() {
        FramebufferConsole.detach()
        buf.deallocate()
    }

    private func type(_ s: String) { for b in s.utf8 { FramebufferConsole.putByte(b) } }

    private func lit(col: Int, row: Int) -> Int {
        var n = 0
        for y in 0..<16 { for x in 0..<8 where buf[(row * 16 + y) * stride + col * 8 + x] == FramebufferConsole.foreground { n += 1 } }
        return n
    }

    func testAttachClearsAndSizesTheGrid() {
        XCTAssertTrue(FramebufferConsole.active)
        XCTAssertEqual(FramebufferConsole.columns, 8)
        XCTAssertEqual(FramebufferConsole.lines, 3)
        XCTAssertEqual(buf[0], FramebufferConsole.background)
        XCTAssertEqual(buf[(h - 1) * stride + w - 1], FramebufferConsole.background)
        XCTAssertEqual(buf[w], 0x1234_5678, "padding past the visible width is not ours")
        XCTAssertGreaterThan(Self.flushed, 0)
    }

    func testGlyphsLandInTheirCells() {
        type("A ")
        XCTAssertGreaterThan(lit(col: 0, row: 0), 10)
        XCTAssertEqual(lit(col: 1, row: 0), 0)
        XCTAssertEqual(FramebufferConsole.cursor.column, 2)
    }

    func testNewlineAndCarriageReturn() {
        type("ab\r\nc")
        XCTAssertEqual(FramebufferConsole.cursor.line, 1)
        XCTAssertEqual(FramebufferConsole.cursor.column, 1)
        XCTAssertGreaterThan(lit(col: 0, row: 1), 0)
    }

    func testWrapAtTheRightEdge() {
        type("123456789")
        XCTAssertEqual(FramebufferConsole.cursor.line, 1)
        XCTAssertEqual(FramebufferConsole.cursor.column, 1)
    }

    func testBackspaceErases() {
        type("W\u{8}")
        XCTAssertEqual(lit(col: 0, row: 0), 0)
        XCTAssertEqual(FramebufferConsole.cursor.column, 0)
    }

    func testScrollMovesTextUp() {
        type("X\nY\nZ\n")                                // 3 lines: the 4th scrolls by one (3/4 -> 1)
        XCTAssertEqual(FramebufferConsole.cursor.line, 2)
        XCTAssertGreaterThan(lit(col: 0, row: 0), 0, "Y moved to the top")
        XCTAssertGreaterThan(lit(col: 0, row: 1), 0, "Z below it")
        XCTAssertEqual(lit(col: 0, row: 2), 0, "the new line is blank")
    }

    func testCellsAimForAbout120Columns() {
        let bw = 3840, bh = 128
        let big = UnsafeMutablePointer<UInt32>.allocate(capacity: bw * bh)
        defer { big.deallocate() }
        FramebufferConsole.attach(address: UInt64(UInt(bitPattern: big)), width: bw, height: bh,
                                  strideBytes: bw * 4, flush: nil)
        XCTAssertEqual(FramebufferConsole.columns, 120, "4K: 32x64 cells")
        XCTAssertEqual(FramebufferConsole.lines, 2)
        FramebufferConsole.attach(address: UInt64(UInt(bitPattern: big)), width: 1920, height: 64,
                                  strideBytes: 1920 * 4, flush: nil)
        XCTAssertEqual(FramebufferConsole.columns, 120, "1080p: 16x32 cells")
    }
}

private func FramebufferConsole_flushed(_ n: Int) { FramebufferConsoleTests.addFlushed(n) }

extension FramebufferConsoleTests {
    static func addFlushed(_ n: Int) { flushed += n }
}

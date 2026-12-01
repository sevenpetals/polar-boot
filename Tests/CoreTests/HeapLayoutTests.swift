// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class HeapLayoutTests: XCTestCase {
    func testClassSizes() {
        XCTAssertEqual(HeapLayout.classSize(0), 16)
        XCTAssertEqual(HeapLayout.classSize(9), 8192)
        XCTAssertEqual(HeapLayout.classCount, 10)
    }

    func testClassIndexRounding() {
        XCTAssertEqual(HeapLayout.classIndex(for: 0), 0)
        XCTAssertEqual(HeapLayout.classIndex(for: 1), 0)
        XCTAssertEqual(HeapLayout.classIndex(for: 16), 0)
        XCTAssertEqual(HeapLayout.classIndex(for: 17), 1)
        XCTAssertEqual(HeapLayout.classIndex(for: 4096), 8)
        XCTAssertEqual(HeapLayout.classIndex(for: 4097), 9)
        XCTAssertEqual(HeapLayout.classIndex(for: 8192), 9)
        XCTAssertNil(HeapLayout.classIndex(for: 8193))
    }

    func testBlocksFitInPageAfterHeader() {
        for idx in 0..<HeapLayout.classCount {
            let n = HeapLayout.blocksPerPage(idx)
            XCTAssertGreaterThan(n, 0)
            let last = HeapLayout.blockOffset(idx, n - 1) + HeapLayout.classSize(idx)
            XCTAssertLessThanOrEqual(last, HeapLayout.pageSize)
            XCTAssertGreaterThan(HeapLayout.blockOffset(idx, n) + HeapLayout.classSize(idx), HeapLayout.pageSize)
            XCTAssertEqual(HeapLayout.blockOffset(idx, 0), 64)
            // every block is at least 16-aligned, and aligned to its size up to 64
            XCTAssertEqual(HeapLayout.blockOffset(idx, 3) % min(HeapLayout.classSize(idx), 64), 0)
        }
        XCTAssertEqual(HeapLayout.blocksPerPage(0), (0x4000 - 64) / 16)
        XCTAssertEqual(HeapLayout.blocksPerPage(9), 1)
    }

    func testLargeGeometry() {
        XCTAssertEqual(HeapLayout.largePayloadOffset(alignment: 16), 64)
        XCTAssertEqual(HeapLayout.largePayloadOffset(alignment: 4096), 4096)
        XCTAssertEqual(HeapLayout.largePageCount(size: 8193, alignment: 16), 1)
        XCTAssertEqual(HeapLayout.largePageCount(size: 0x4000 - 64, alignment: 16), 1)
        XCTAssertEqual(HeapLayout.largePageCount(size: 0x4000 - 63, alignment: 16), 2)
        XCTAssertEqual(HeapLayout.largePageCount(size: 100, alignment: 0x4000), 2)
        XCTAssertTrue(HeapLayout.isPowerOfTwo(0x4000)); XCTAssertFalse(HeapLayout.isPowerOfTwo(0x6000)); XCTAssertFalse(HeapLayout.isPowerOfTwo(0))
    }
}

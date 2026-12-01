// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// The allocator whose output ends up in the device tree, so it has to match
/// m1n1's arithmetic and not merely resemble it.
///
/// The test is the layout m1n1 actually produced on this MacBook Air: five
/// carvings in a fixed order, perfectly contiguous, with one guard page below
/// all of them and the reported span ending there.
final class TopOfMemoryTests: XCTestCase {
    private static let base: UInt64 = 0x8_0207_8000
    private static let size: UInt64 = 0x1_dd65_4000        // top = 0x9df6cc000

    override func setUp() {
        TopOfMemory.start(base: Self.base, size: Self.size)
    }

    func testTheObservedLayoutFromTheMachine() {
        // isp heap, log buffer, hw-cal-a, hw-cal-b, globals — m1n1's order
        XCTAssertEqual(TopOfMemory.carve(0x1ac000), 0x9_df52_0000)
        XCTAssertEqual(TopOfMemory.carve(0x4000), 0x9_df51_c000)
        XCTAssertEqual(TopOfMemory.carve(0x8000), 0x9_df51_4000)
        XCTAssertEqual(TopOfMemory.carve(0x4000), 0x9_df51_0000)
        XCTAssertEqual(TopOfMemory.carve(0x14000), 0x9_df4f_c000)
        // and what the payload is told, which is one guard page below the last
        XCTAssertEqual(TopOfMemory.usableRAM?.base, Self.base)
        XCTAssertEqual(TopOfMemory.usableRAM?.size, 0x1_dd48_0000)
        XCTAssertEqual(Self.base + 0x1_dd48_0000, 0x9_df4f_8000)
    }

    /// Every carving is contiguous with the one before: the guard page is below
    /// all of them, not between them. Getting this wrong shifts every address
    /// after the first.
    func testTheCarvingsAreContiguousAndTheGuardPageIsOnlyOne() {
        let first = TopOfMemory.carve(0x8000)!
        let second = TopOfMemory.carve(0x4000)!
        let third = TopOfMemory.carve(0x4000)!
        XCTAssertEqual(first + 0x8000, Self.base + Self.size)
        XCTAssertEqual(second + 0x4000, first)
        XCTAssertEqual(third + 0x4000, second)
        // one page of slack below the lowest, and no more
        XCTAssertEqual(TopOfMemory.usableRAM!.base + TopOfMemory.usableRAM!.size,
                       third - TopOfMemory.page)
    }

    func testSizesAreRoundedUpToAPage() {
        XCTAssertEqual(TopOfMemory.carve(1), Self.base + Self.size - TopOfMemory.page)
        XCTAssertEqual(TopOfMemory.usableRAM!.size, Self.size - 2 * TopOfMemory.page)
        let next = TopOfMemory.carve(0x4001)!
        XCTAssertEqual(next, Self.base + Self.size - TopOfMemory.page - 0x8000)
    }

    func testAnEmptyOrAbsurdRequestIsRefused() {
        XCTAssertNil(TopOfMemory.carve(0))
        XCTAssertNil(TopOfMemory.carve(Self.size))
        XCTAssertNil(TopOfMemory.carve(Self.size * 2))
        // and refusing changed nothing
        XCTAssertEqual(TopOfMemory.usableRAM?.size, Self.size)
    }

    /// The span it reports is the only thing a tree should be told, so it has to
    /// track every carving.
    func testTheReportedSpanShrinksWithEachCarving() {
        var expected = Self.size - TopOfMemory.page      // the guard page
        for bytes in [UInt64(0x4000), 0x8000, 0x14000] {
            _ = TopOfMemory.carve(bytes)
            expected -= bytes
            XCTAssertEqual(TopOfMemory.usableRAM?.size, expected)
        }
    }

    func testBeforeItIsStartedThereIsNothingToCarve() {
        TopOfMemory.start(base: 0, size: 0)
        XCTAssertNil(TopOfMemory.carve(0x4000))
        XCTAssertNil(TopOfMemory.usableRAM)
    }
}

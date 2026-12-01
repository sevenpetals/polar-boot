// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Slab geometry for the heap. Pure arithmetic; shared with the host unit
// tests. Pages are 16 KB; each slab page starts with a 64-byte header and
// is then carved into equal power-of-two blocks.

enum HeapLayout {
    static let pageSize: UInt64 = 0x4000
    static let headerSize: UInt64 = 64
    static let classCount = 10                     // 16, 32, ... 8192
    static let minBlock: UInt64 = 16
    static let maxBlock: UInt64 = 8192
    /// Largest alignment served by whole-page allocations (page granule).
    static let maxAlignment: UInt64 = pageSize

    static func classSize(_ index: Int) -> UInt64 { minBlock << UInt64(index) }

    /// Smallest class holding `size` bytes, nil when it needs whole pages.
    static func classIndex(for size: UInt64) -> Int? {
        if size > maxBlock { return nil }
        var idx = 0
        while classSize(idx) < size { idx += 1 }
        return idx
    }

    static func blocksPerPage(_ index: Int) -> UInt64 { (pageSize - headerSize) / classSize(index) }
    static func blockOffset(_ index: Int, _ block: UInt64) -> UInt64 { headerSize + block * classSize(index) }

    /// Pages needed for a large allocation that returns `page + payloadOffset`.
    static func largePayloadOffset(alignment: UInt64) -> UInt64 { alignment > headerSize ? alignment : headerSize }
    static func largePageCount(size: UInt64, alignment: UInt64) -> UInt64 {
        (size + largePayloadOffset(alignment: alignment) + pageSize - 1) / pageSize
    }

    static func isPowerOfTwo(_ v: UInt64) -> Bool { v != 0 && v & (v - 1) == 0 }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Memory carved off the top of RAM and never given back.
//
// Some of what a payload is handed has to live somewhere the payload will not
// step on, and cannot live in the page allocator: the ISP's heap, a log buffer,
// the GPU's init data. m1n1 takes those off the top of usable RAM and then tells
// the payload that RAM ends lower down, which is why its `/memory` span is
// 0x1d4000 shorter than the machine's.
//
// This is m1n1's `top_of_memory_alloc` (utils.c), and it is worth matching
// exactly rather than approximately, because the addresses end up in the device
// tree and the conformance test compares them:
//
//   * a bump-down cursor, sizes rounded up to a page, no free;
//   * exactly **one** guard page in total, not one per allocation — the first
//     allocation puts it below itself, and every later one slides it down.
//
// Nothing else may shrink the usable span: this type owns it, and `usableRAM`
// is what the tree is told.
//
// Two things it deliberately does not do. It does not unmap what it carves —
// m1n1 leaves its own mapping alone too, and the buffers have to stay writable.
// And it does not tell `PageAllocator`, which could not represent these pages
// anyway: that allocator's bitmap is one page and covers only the first 2 GB
// above `ramBase`.

enum TopOfMemory {
    static let page: UInt64 = 16 * 1024

    /// The span a payload is told about: everything below what we have carved.
    nonisolated(unsafe) static private(set) var base: UInt64 = 0
    nonisolated(unsafe) static private(set) var size: UInt64 = 0
    nonisolated(unsafe) static private var guardPageTaken = false

    /// Whatever iBoot said, before anything was carved. Called once, early.
    static func start(base: UInt64, size: UInt64) {
        self.base = base
        self.size = size
        guardPageTaken = false
    }

    /// The usable span as it stands, which is what `/memory` gets told.
    static var usableRAM: (base: UInt64, size: UInt64)? {
        size == 0 ? nil : (base, size)
    }

    /// What a request of `bytes` actually costs. m1n1's callers spell this
    /// `ALIGN_UP(size, SZ_16K)` at the call site; it is here so that a caller
    /// who needs to know the cost before carving — or a test of the layout —
    /// asks the allocator rather than repeating the arithmetic.
    static func align(_ bytes: UInt64) -> UInt64 {
        (bytes + page - 1) & ~(page - 1)
    }

    /// Take `bytes` off the top. nil when there is not enough left, which on a
    /// machine with gigabytes free means the caller has asked for something
    /// absurd and should be believed rather than accommodated.
    static func carve(_ bytes: UInt64) -> UInt64? {
        guard bytes > 0, size > 0 else { return nil }
        let rounded = align(bytes)
        // m1n1's rule, and the reason the arithmetic is not just "subtract":
        // the guard page exists once, below everything handed out.
        let needed = rounded + (guardPageTaken ? 0 : page)
        guard needed <= size, size - needed >= page else { return nil }
        size -= rounded
        let address = base + size
        if !guardPageTaken {
            size -= page
            guardPageTaken = true
            return address
        }
        // The guard page is already there: slide it down by allocating above it.
        return address + page
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Physical page allocator over the RAM after the image: a bitmap of 16 KB
// pages. The bitmap itself lives in the first page of the managed region,
// so no static storage is needed. First-fit; good enough until slab lands.

enum PageAllocator {
    static let pageSize: UInt64 = 0x4000          // 16 KB
    static let pageShift: UInt64 = 14

    nonisolated(unsafe) static var regionBase = PhysicalAddress(0)
    nonisolated(unsafe) static var pageCount: UInt64 = 0
    nonisolated(unsafe) static var freePages: UInt64 = 0
    nonisolated(unsafe) static var bitmap: UnsafeMutablePointer<UInt64>? = nil
    nonisolated(unsafe) static var nextHint: UInt64 = 0

    private static var bitmapWords: UInt64 { (pageCount + 63) / 64 }

    /// Manage all of [start, end). The image range is marked used; the bitmap
    /// lives in `bitmapPage` (caller picks a page nothing else uses: one
    /// 16 KB page tracks 131072 pages = 2 GB).
    static func initialize(start: PhysicalAddress, end: PhysicalAddress,
                           image: PhysicalAddress, imageEnd: PhysicalAddress,
                           bitmapPage: PhysicalAddress) {
        let base = start.alignedUp(to: pageSize)
        regionBase = base
        pageCount = min((end.raw - base.raw) >> pageShift, pageSize * 8)
        let bmPage = bitmapPage.alignedDown(to: pageSize)
        let bm = UnsafeMutablePointer<UInt64>(bitPattern: UInt(bmPage.raw))!
        for i in 0..<Int(pageSize / 8) { bm[i] = 0 }
        bitmap = bm
        freePages = pageCount
        reserve(image, size: imageEnd.raw - image.raw)
        reserve(bmPage, size: pageSize)
        nextHint = (bmPage.raw + pageSize - base.raw) >> pageShift
    }

    /// Mark [pa, pa+size) as used (clipped to the managed region).
    static func reserve(_ pa: PhysicalAddress, size: UInt64) {
        guard bitmap != nil, size > 0 else { return }
        let first = pa.alignedDown(to: pageSize)
        let last = (pa + size - 1).alignedDown(to: pageSize)
        var p = first
        while p.raw <= last.raw {
            if p.raw >= regionBase.raw {
                let idx = (p.raw - regionBase.raw) >> pageShift
                if idx >= pageCount { break }
                if !isUsed(page: idx) { markUsed(page: idx) }
            }
            p = p + pageSize
        }
    }

    private static func markUsed(page: UInt64) {
        bitmap![Int(page / 64)] |= 1 << (page % 64)
        freePages -= 1
    }
    private static func markFree(page: UInt64) {
        bitmap![Int(page / 64)] &= ~(1 << (page % 64))
        freePages += 1
    }
    private static func isUsed(page: UInt64) -> Bool {
        bitmap![Int(page / 64)] & (1 << (page % 64)) != 0
    }

    /// Every run of used pages, merged: what a payload must not reuse while
    /// something we started still DMAs into our allocations.
    static func usedRuns(_ body: (_ base: UInt64, _ size: UInt64) -> Void) {
        guard bitmap != nil else { return }
        var start: UInt64? = nil
        for p in 0...pageCount {
            let used = p < pageCount && isUsed(page: p)
            if used, start == nil { start = p }
            if !used, let s = start {
                body(regionBase.raw + (s << pageShift), (p - s) << pageShift)
                start = nil
            }
        }
    }

    /// Allocate `count` contiguous zeroed pages. Returns nil when exhausted.
    static func allocate(pages count: UInt64 = 1) -> PhysicalAddress? {
        guard let _ = bitmap, count > 0, count <= freePages else { return nil }
        var start = nextHint
        var tries: UInt64 = 0
        while tries < 2 {
            var run: UInt64 = 0
            var p = start
            while p < pageCount {
                if isUsed(page: p) { run = 0 } else {
                    run += 1
                    if run == count {
                        let first = p + 1 - count            // not p - count + 1: p can be 0
                        for q in first...p { markUsed(page: q) }
                        nextHint = p + 1
                        let pa = regionBase + (first << pageShift)
                        zero(pa, bytes: count << pageShift)
                        return pa
                    }
                }
                p += 1
            }
            start = 0; tries += 1                 // wrap once
        }
        return nil
    }

    static func free(_ pa: PhysicalAddress, pages count: UInt64 = 1) {
        let first = (pa.raw - regionBase.raw) >> pageShift
        for q in first..<(first + count) { markFree(page: q) }
        if first < nextHint { nextHint = first }
    }

    private static func zero(_ pa: PhysicalAddress, bytes: UInt64) {
        let p = UnsafeMutablePointer<UInt64>(bitPattern: UInt(pa.raw))!
        for i in 0..<Int(bytes / 8) { p[i] = 0 }
    }
}

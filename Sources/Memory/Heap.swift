// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The heap behind Embedded Swift's posix_memalign/free: size-class slabs
// on top of PageAllocator, whole pages for anything bigger. Bookkeeping
// lives in one page allocated at initialize(). Slab pages are never handed
// back (fine for a monitor; revisit when drivers churn memory).
//
// Page header (64 bytes, at every slab or large allocation's first page):
//   [0] magic (u64)   SLAB 0x4241_4c53 / BIGA 0x4147_4942
//   [1] classIndex (slab) / pageCount (large)
//   [2] usedCount (slab)

enum Heap {
    static let slabMagic: UInt64 = 0x4241_4c53
    static let largeMagic: UInt64 = 0x4147_4942

    nonisolated(unsafe) static var book: UnsafeMutablePointer<UInt64>? = nil
    // bookkeeping page layout (u64 slots)
    private static let freeListBase = 0          // [0..<10]  head of each class free list
    private static let usedBase = 16             // [16..<26] blocks in use per class
    private static let freeBase = 32             // [32..<42] free blocks per class
    private static let slabPagesSlot = 48
    private static let largePagesSlot = 49
    private static let largeAllocsSlot = 50

    static var isInitialized: Bool { book != nil }

    static func initialize() -> Bool {
        guard book == nil, let page = PageAllocator.allocate() else { return book != nil }
        book = UnsafeMutablePointer<UInt64>(bitPattern: UInt(page.raw))
        return true
    }

    // MARK: - allocation

    /// Returns 0 on failure.
    static func allocate(size: UInt64, alignment: UInt64) -> UInt64 {
        guard let b = book else { return 0 }
        let want = max(size, 1)
        let align = max(alignment, 1)
        guard HeapLayout.isPowerOfTwo(align), align <= HeapLayout.maxAlignment else { return 0 }

        if align <= HeapLayout.headerSize, let idx = HeapLayout.classIndex(for: max(want, align)) {
            if b[freeListBase + idx] == 0, !refill(idx) { return 0 }
            let block = b[freeListBase + idx]
            b[freeListBase + idx] = UnsafeMutablePointer<UInt64>(bitPattern: UInt(block))!.pointee
            b[usedBase + idx] += 1
            b[freeBase + idx] -= 1
            let hdr = UnsafeMutablePointer<UInt64>(bitPattern: UInt(block & ~(HeapLayout.pageSize - 1)))!
            hdr[2] += 1
            return block
        }

        let pages = HeapLayout.largePageCount(size: want, alignment: align)
        guard let p = PageAllocator.allocate(pages: pages) else { return 0 }
        let hdr = UnsafeMutablePointer<UInt64>(bitPattern: UInt(p.raw))!
        hdr[0] = largeMagic; hdr[1] = pages; hdr[2] = 0
        b[largePagesSlot] += pages
        b[largeAllocsSlot] += 1
        return p.raw + HeapLayout.largePayloadOffset(alignment: align)
    }

    /// Carve a fresh slab page for class `idx` and thread its blocks.
    private static func refill(_ idx: Int) -> Bool {
        guard let b = book, let p = PageAllocator.allocate() else { return false }
        let hdr = UnsafeMutablePointer<UInt64>(bitPattern: UInt(p.raw))!
        hdr[0] = slabMagic; hdr[1] = UInt64(idx); hdr[2] = 0
        let n = HeapLayout.blocksPerPage(idx)
        var i: UInt64 = 0
        while i < n {
            let addr = p.raw + HeapLayout.blockOffset(idx, i)
            let next: UInt64 = i + 1 < n ? p.raw + HeapLayout.blockOffset(idx, i + 1) : b[freeListBase + idx]
            UnsafeMutablePointer<UInt64>(bitPattern: UInt(addr))!.pointee = next
            i += 1
        }
        b[freeListBase + idx] = p.raw + HeapLayout.blockOffset(idx, 0)
        b[freeBase + idx] += n
        b[slabPagesSlot] += 1
        return true
    }

    static func free(_ addr: UInt64) {
        guard let b = book, addr != 0 else { return }
        let page = addr & ~(HeapLayout.pageSize - 1)
        let hdr = UnsafeMutablePointer<UInt64>(bitPattern: UInt(page))!
        switch hdr[0] {
        case slabMagic:
            let idx = Int(hdr[1])
            UnsafeMutablePointer<UInt64>(bitPattern: UInt(addr))!.pointee = b[freeListBase + idx]
            b[freeListBase + idx] = addr
            b[usedBase + idx] -= 1
            b[freeBase + idx] += 1
            hdr[2] -= 1
        case largeMagic:
            let pages = hdr[1]
            hdr[0] = 0
            b[largePagesSlot] -= pages
            b[largeAllocsSlot] -= 1
            PageAllocator.free(PhysicalAddress(page), pages: pages)
        default:
            Console.write("heap: bad free of "); Console.writeHex(addr); Console.putByte(0x0a)
            CPU.halt()
        }
    }

    // MARK: - stats

    static func used(class idx: Int) -> UInt64 { book?[usedBase + idx] ?? 0 }
    static func free(class idx: Int) -> UInt64 { book?[freeBase + idx] ?? 0 }
    static var slabPages: UInt64 { book?[slabPagesSlot] ?? 0 }
    static var largePages: UInt64 { book?[largePagesSlot] ?? 0 }
    static var largeAllocations: UInt64 { book?[largeAllocsSlot] ?? 0 }
    static var usedBlocks: UInt64 {
        var n: UInt64 = 0
        for i in 0..<HeapLayout.classCount { n += used(class: i) }
        return n
    }

    static func dump() {
        guard isInitialized else { Console.writeLine("heap: not initialized"); return }
        Console.writeLine("  class   used   free")
        for i in 0..<HeapLayout.classCount {
            Console.write("  "); Console.writeDecimal(HeapLayout.classSize(i))
            Console.write(HeapLayout.classSize(i) < 100 ? "     " : HeapLayout.classSize(i) < 1000 ? "    " : "   ")
            Console.writeDecimal(used(class: i)); Console.write("   ")
            Console.writeDecimal(free(class: i)); Console.putByte(0x0a)
        }
        Console.write("  slab pages "); Console.writeDecimal(slabPages)
        Console.write(", large pages "); Console.writeDecimal(largePages)
        Console.write(" in "); Console.writeDecimal(largeAllocations); Console.writeLine(" allocations")
    }
}

// Entry points for the C shims in Sources/Runtime/runtime.c (the Swift
// compiler refuses to define `free` itself: reserved runtime name).
@_cdecl("polarboot_heap_alloc")
public func polarboot_heap_alloc(_ size: UInt, _ alignment: UInt) -> UInt {
    guard Heap.isInitialized else {
        Console.writeLine("heap: allocation before Heap.initialize()")
        CPU.halt()
    }
    return UInt(Heap.allocate(size: UInt64(size), alignment: UInt64(alignment)))
}

@_cdecl("polarboot_heap_free")
public func polarboot_heap_free(_ address: UInt) {
    Heap.free(UInt64(address))
}

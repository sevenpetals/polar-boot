// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// 16 KB granule, 48-bit VA (T0SZ = 16): L0 (2 entries) -> L1 -> L2 -> L3.
// Blocks are only legal at L2 (32 MB) with this granule; L3 maps 16 KB pages.

struct TranslationResult {
    var physical: PhysicalAddress
    var level: Int              // level of the leaf entry (2 = 32 MB block, 3 = page)
    var entry: PageTableEntry
}

/// A stage-1 page table rooted at a physical page. The table pages are
/// accessed through the identity map, so this only works while PA == VA for
/// the allocator region (true for everything Phase 2 does).
struct PageTable {
    let root: PhysicalAddress
    /// Level of the root table: 0 for stage-1 48-bit VA; 1 for stage-2 with a
    /// 40-bit IPA (VTCR_EL2.SL0 = level 1, 16 entries).
    var startLevel: Int = 0
    /// Stage-2 tables use the MemAttr/S2AP leaf format.
    var stage2: Bool = false

    static func allocateRoot(startLevel: Int = 0, stage2: Bool = false) -> PageTable? {
        guard let p = PageAllocator.allocate() else { return nil }
        return PageTable(root: p, startLevel: startLevel, stage2: stage2)
    }

    private static func entries(_ pa: PhysicalAddress) -> UnsafeMutablePointer<PageTableEntry> {
        UnsafeMutablePointer<PageTableEntry>(bitPattern: UInt(pa.raw))!
    }

    /// Map [va, va+size) -> [pa, pa+size). Both must be 16 KB aligned. Uses
    /// 32 MB L2 blocks where alignment allows. Returns false on OOM.
    @discardableResult
    func map(_ va: VirtualAddress, to pa: PhysicalAddress, size: UInt64, _ attrs: MemoryAttributes) -> Bool {
        precondition(va.isAligned(to: Granule16K.pageSize) && pa.isAligned(to: Granule16K.pageSize)
                     && size % Granule16K.pageSize == 0, "unaligned mapping")
        var v = va, p = pa, remaining = size
        while remaining > 0 {
            let useBlock = remaining >= Granule16K.l2BlockSize
                && v.isAligned(to: Granule16K.l2BlockSize) && p.isAligned(to: Granule16K.l2BlockSize)
            let leafLevel = useBlock ? 2 : 3
            let step = useBlock ? Granule16K.l2BlockSize : Granule16K.pageSize
            guard let table = walkToTable(for: v, level: leafLevel, allocate: true) else { return false }
            let idx = Granule16K.index(v, level: leafLevel)
            if stage2 {
                table[idx] = useBlock ? .stage2Block(p, attrs) : .stage2Page(p, attrs)
            } else {
                table[idx] = useBlock ? .block(p, attrs) : .page(p, attrs)
            }
            v = v + step; p = p + step; remaining -= step
        }
        return true
    }

    /// Remove mappings in [va, va+size). Tables are not reclaimed.
    func unmap(_ va: VirtualAddress, size: UInt64) {
        var v = va
        let end = va + size
        while v < end {
            if let (table, idx, level) = leaf(for: v) {
                table[idx] = .invalid
                v = v + (level == 2 ? Granule16K.l2BlockSize : Granule16K.pageSize)
            } else {
                v = v + Granule16K.pageSize
            }
        }
    }

    /// Software walk, mirrors what the MMU does.
    func translate(_ va: VirtualAddress) -> TranslationResult? {
        guard let (table, idx, level) = leaf(for: va) else { return nil }
        let e = table[idx]
        let shift = Granule16K.shift(level: level)
        let offset = va.raw & ((1 << shift) - 1)
        return TranslationResult(physical: PhysicalAddress((e.raw & PageTableEntry.addressMask & ~((1 << shift) - 1)) | offset),
                                 level: level, entry: e)
    }

    /// Print each level's entry for `va` (monitor `walk`).
    func dumpWalk(_ va: VirtualAddress) {
        var table = Self.entries(root)
        var level = startLevel
        while true {
            let idx = Granule16K.index(va, level: level)
            let e = table[idx]
            Console.write("  L"); Console.writeDecimal(UInt64(level))
            Console.write("["); Console.writeDecimal(UInt64(idx)); Console.write("] = ")
            Console.writeHex(e.raw)
            if !e.isValid { Console.writeLine("  invalid"); return }
            if level == 3 { Console.writeLine("  page"); return }
            if e.isBlock { Console.writeLine("  block"); return }
            Console.writeLine("  table")
            table = Self.entries(e.outputAddress)
            level += 1
        }
    }

    // MARK: - internals

    /// Table pointer, index and level of the leaf descriptor covering `va`.
    private func leaf(for va: VirtualAddress) -> (UnsafeMutablePointer<PageTableEntry>, Int, Int)? {
        var table = Self.entries(root)
        var level = startLevel
        while true {
            let idx = Granule16K.index(va, level: level)
            let e = table[idx]
            if !e.isValid { return nil }
            if level == 3 || e.isBlock { return (table, idx, level) }
            table = Self.entries(e.outputAddress)
            level += 1
        }
    }

    /// Replace a block descriptor at `level` with a table of 2048 entries at
    /// `level + 1` carrying the same attributes (16 KB: L2 block -> L3 pages).
    private static func split(block e: PageTableEntry, level: Int) -> PhysicalAddress? {
        guard let next = PageAllocator.allocate() else { return nil }
        let sub = Self.entries(next)
        let subShift = Granule16K.shift(level: level + 1)
        let attrs = e.raw & ~PageTableEntry.addressMask
        let base = e.raw & PageTableEntry.addressMask
        let leafBit: UInt64 = (level + 1 == 3) ? PageTableEntry.tableOrPage : 0
        for i in 0..<Granule16K.entries {
            sub[i] = PageTableEntry(raw: (base + (UInt64(i) << subShift)) | attrs | leafBit)
        }
        CPU.dsb()
        return next
    }

    /// Descend to the table at `level` covering `va`, creating intermediate
    /// tables on the way when `allocate` is set.
    private func walkToTable(for va: VirtualAddress, level target: Int, allocate: Bool)
        -> UnsafeMutablePointer<PageTableEntry>? {
        var table = Self.entries(root)
        var level = startLevel
        while level < target {
            let idx = Granule16K.index(va, level: level)
            let e = table[idx]
            if e.isTable {
                table = Self.entries(e.outputAddress)
            } else if !e.isValid && allocate {
                guard let next = PageAllocator.allocate() else { return nil }
                table[idx] = .table(next)
                table = Self.entries(next)
            } else if e.isBlock && allocate {
                guard let next = Self.split(block: e, level: level) else { return nil }
                table[idx] = .table(next)
                if MMU.isEnabled { if stage2 { CPU.TLB.invalidateStage12() } else { CPU.TLB.invalidateCurrentEL() } }
                table = Self.entries(next)
            } else {
                return nil                      // a block is in the way, or not allocating
            }
            level += 1
        }
        return table
    }
}

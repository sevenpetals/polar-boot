// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Apple SART: the thing that stands between ANS and memory, and is not a DART.
//
// A DART translates — a device issues an IOVA and page tables turn it into a
// physical address. A SART does not translate at all. It is a list of sixteen
// physical ranges the device is *allowed* to touch, and the addresses the device
// sees are raw physical addresses. There are no page tables, no IOVA allocator
// and nothing to invalidate.
//
// That distinction is the reason the NVMe work is tractable. This tree's SIO
// support has been stuck for a while on a DART fault nobody has explained
// (`doc/hardware.md`), and if ANS needed a DART it would walk into the same
// wall. It does not: `/arm-io/ans` has `iommu-parent` pointing at
// `/arm-io/sart-ans`, and m1n1's own SART path just adds an allowed region and
// hands the device the physical address.
//
// Layout follows m1n1's src/sart.c. Only version 2 is here, which is what t8103
// reports; the other three exist and differ in where the size field lives.
//
// **Sixteen entries, and iBoot owns some of them.** Read off this machine, with
// m1n1 running:
//
//      0  flags 0xff  size      1  paddr 0x23d2b8000
//      1  flags 0xff  size      4  paddr 0x23e414000
//      2  flags 0xff  size     52  paddr 0x23e434000
//      3  flags 0xff  size     52  paddr 0x9ffe20000
//      5  flags 0xea  size    416  paddr 0x800034000
//
// Five in use, eleven free — and note that entry 4 is free while 5 is not, so
// "the first free one" is a scan and not a count. Any entry with non-zero flags
// belongs to somebody else and must never be written.

import _Volatile

struct SART {
    enum Version {
        /// t8103 and friends. `sart-version = 2` in the device tree.
        case v2
        /// Same idea, size moved to its own register. Not exercised here.
        case v3

        var configOffset: UInt { 0x00 }
        var addressOffset: UInt { self == .v3 ? 0x40 : 0x40 }
        var sizeOffset: UInt? { self == .v3 ? 0x80 : nil }
        /// Flags that mean "the device may read and write this".
        var allowFlags: UInt32 { 0xff }
    }

    let base: UInt
    let version: Version

    /// Sixteen, on every version m1n1 knows about.
    static let entryCount = 16
    /// The unit of both the size field and the address field.
    static let granule: UInt64 = 4096

    private func reg(_ off: UInt) -> VolatileMappedRegister<UInt32> {
        .init(unsafeBitPattern: base + off)
    }

    struct Entry {
        let index: Int
        let flags: UInt8
        /// In bytes, not the 4 KB units the register holds.
        let size: UInt64
        let physical: PhysicalAddress

        /// Somebody else's. iBoot programs several before we ever run, and
        /// overwriting one would revoke an allowance something is relying on.
        var isOccupied: Bool { flags != 0 }
        var isEmpty: Bool { flags == 0 && size == 0 && physical.raw == 0 }
    }

    func entry(_ index: Int) -> Entry? {
        guard index >= 0, index < Self.entryCount else { return nil }
        let config = reg(version.configOffset + UInt(index) * 4).load()
        let address = reg(version.addressOffset + UInt(index) * 4).load()
        // v2 packs the flags and the size into one register; v3 splits them.
        let flags = UInt8(truncatingIfNeeded: config >> 24)
        let pages: UInt32
        if let sizeOffset = version.sizeOffset {
            pages = reg(sizeOffset + UInt(index) * 4).load()
        } else {
            pages = config & 0x00ff_ffff
        }
        return Entry(index: index, flags: flags,
                     size: UInt64(pages) * Self.granule,
                     physical: PhysicalAddress(UInt64(address) * Self.granule))
    }

    /// The first entry nobody is using — a scan, because the free ones are not
    /// contiguous: on this machine 4 is free and 5 is not.
    var firstFree: Int? {
        for index in 0..<Self.entryCount {
            guard let entry = entry(index) else { continue }
            if entry.isEmpty { return index }
        }
        return nil
    }

    var occupiedCount: Int {
        var count = 0
        for index in 0..<Self.entryCount where entry(index)?.isOccupied == true {
            count += 1
        }
        return count
    }

    /// Find it in Apple's tree. `sart-version` says which layout; a version we
    /// have not ported is nil rather than a guess, because guessing here means
    /// reading the size out of the wrong register.
    static func discover(_ adt: ADT, armIO: ADT.Node, node: ADT.Node) -> SART? {
        guard let reg = adt.property(node, "reg")?.u64 else { return nil }
        let base = adt.resolve(reg, through: armIO)
        guard base != 0 else { return nil }
        let version = adt.property(node, "sart-version")?.u32 ?? 0
        switch version {
        case 2: return SART(base: UInt(base), version: .v2)
        case 3: return SART(base: UInt(base), version: .v3)
        default: return nil
        }
    }

    /// Look one up by its name in the device tree ("sart-ans").
    static func named(_ adt: ADT, armIO: ADT.Node,
                      _ wanted: UnsafeBufferPointer<UInt8>) -> SART? {
        guard let node = adt.child(armIO, named: wanted) else { return nil }
        return discover(adt, armIO: armIO, node: node)
    }

    /// Print the table. Read-only, and the shape of the output is what the
    /// hardware check greps for.
    func describe() {
        Console.write("  sart at ")
        Console.writeHex(UInt64(base))
        Console.write("  version ")
        Console.writeDecimal(version == .v2 ? 2 : 3)
        Console.putByte(0x0a)
        for index in 0..<Self.entryCount {
            guard let entry = entry(index) else { continue }
            Console.write("    [")
            Console.writeDecimal(UInt64(index))
            Console.write("] ")
            if entry.isEmpty {
                Console.writeLine("free")
                continue
            }
            Console.write("flags ")
            Console.writeHex(UInt64(entry.flags), digits: 2)
            Console.write("  size ")
            Console.writeHex(entry.size)
            Console.write("  paddr ")
            Console.writeHex(entry.physical.raw)
            Console.putByte(0x0a)
        }
        Console.write("  ")
        Console.writeDecimal(UInt64(occupiedCount))
        Console.writeLine(" of 16 in use; every one with non-zero flags is iBoot's")
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// What a lit display needs kept out of a payload's hands.
//
// The DCP keeps running after we jump: it scans out our surface through DART
// tables we built, and its IOMFB block, AFK rings and RTKit buffers are pages
// we allocated. Hand those to a payload as free RAM and the first kernel that
// allocates over them takes the picture down — U-Boot and the EFI loader live
// in a few low megabytes and get away with it, FreeBSD's kernel does not.
//
// The snapshot is every page the allocator has in use when the display goes
// live: a superset (our own page tables come along), but a few megabytes of
// over-reservation beats guessing which allocation the firmware still reads.

enum DisplayHandoff {
    nonisolated(unsafe) static private(set) var runs: [(base: UInt64, size: UInt64)] = []

    static func capture() {
        var r: [(base: UInt64, size: UInt64)] = []
        PageAllocator.usedRuns { base, size in r.append((base, size)) }
        runs = r
        var total: UInt64 = 0
        for x in r { total += x.size }
        Console.write("display: "); Console.writeDecimal(UInt64(r.count))
        Console.write(" runs, "); Console.writeDecimal(total >> 20)
        Console.writeLine(" MB kept from the payload")
    }
}

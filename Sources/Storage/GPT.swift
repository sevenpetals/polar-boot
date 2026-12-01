// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The partition table, read the way `FDT` reads a device tree: nothing is
// trusted until it has been cross-checked, and every accessor can say no.
//
// Two things about GPT on this machine are not what a reader of the spec would
// assume, and both are silent when got wrong:
//
//   * **The sector size is 4096**, not 512. The header lives at LBA 1, which is
//     byte 4096, not byte 512. Read it at the wrong offset and you get whatever
//     the filesystem put there — usually zeros, occasionally something that
//     almost parses. So the sector size always comes from the device, and
//     `myLBA == 1` is the cross-check that catches a wrong guess immediately.
//   * **PARTUUID is the partition's *unique* GUID, not its type.** Every ESP on
//     every machine shares one type GUID; matching on it finds "an ESP", which
//     is not the same as finding "the one the boot policy named".
//
// The header CRC and the entry-array CRC are both verified. `CRC32` is already
// in this tree for the serial protocol, so it costs nothing, and it is the
// difference between "parsed a GPT" and "parsed whatever was in the buffer".

struct GPT {
    /// What the header says. The fields nothing uses are not kept.
    let firstUsableLBA: UInt64
    let lastUsableLBA: UInt64
    let diskGUID: GUID
    let entryLBA: UInt64
    let entryCount: UInt32
    let entrySize: UInt32
    let entriesCRC: UInt32

    static let signature: UInt64 = 0x5452_4150_2049_4645     // "EFI PART", LE
    static let headerSize = 92
    /// Enough entries for any real disk; a header claiming more is refused
    /// rather than believed, because the count scales the read.
    static let maxEntries: UInt32 = 512

    struct Partition {
        let index: Int
        let type: GUID
        let unique: GUID
        let firstLBA: UInt64
        let lastLBA: UInt64
        let attributes: UInt64

        var blockCount: UInt64 { lastLBA >= firstLBA ? lastLBA - firstLBA + 1 : 0 }
        var isUsed: Bool { !type.isZero && lastLBA >= firstLBA }
    }

    /// Read and validate the primary header.
    ///
    /// `scratch` must be at least one block. Returns nil for anything that does
    /// not check out — a bad signature, a header that does not know its own
    /// address, a CRC that does not match, a size that would not fit.
    init?<D: BlockDevice>(_ device: D, scratch: UnsafeMutableRawBufferPointer) {
        let blockSize = Int(device.blockSize)
        guard blockSize >= Self.headerSize, scratch.count >= blockSize,
              let start = scratch.baseAddress,
              device.read(lba: 1, count: 1, into: start) else { return nil }

        guard start.loadUnaligned(fromByteOffset: 0, as: UInt64.self) == Self.signature
        else { return nil }

        let headerSize = start.loadUnaligned(fromByteOffset: 12, as: UInt32.self)
        // A header shorter than the fields we read, or longer than a block,
        // is not something to guess about.
        guard headerSize >= UInt32(Self.headerSize),
              headerSize <= UInt32(blockSize) else { return nil }

        // `myLBA` is the cross-check that catches a wrong sector size: read at
        // the wrong offset and this is never 1.
        guard start.loadUnaligned(fromByteOffset: 24, as: UInt64.self) == 1
        else { return nil }

        let stored = start.loadUnaligned(fromByteOffset: 16, as: UInt32.self)
        var crc = CRC32()
        crc.update(UnsafeRawBufferPointer(start: start, count: 16))
        crc.update(zeros: 4)                       // the CRC field reads as zero
        crc.update(UnsafeRawBufferPointer(start: start.advanced(by: 20),
                                          count: Int(headerSize) - 20))
        guard crc.value == stored else { return nil }

        firstUsableLBA = start.loadUnaligned(fromByteOffset: 40, as: UInt64.self)
        lastUsableLBA = start.loadUnaligned(fromByteOffset: 48, as: UInt64.self)
        guard let disk = GUID(raw: start.advanced(by: 56), count: 16) else { return nil }
        diskGUID = disk
        entryLBA = start.loadUnaligned(fromByteOffset: 72, as: UInt64.self)
        entryCount = start.loadUnaligned(fromByteOffset: 80, as: UInt32.self)
        entrySize = start.loadUnaligned(fromByteOffset: 84, as: UInt32.self)
        entriesCRC = start.loadUnaligned(fromByteOffset: 88, as: UInt32.self)

        // The entry size is read, never assumed to be 128 — the spec allows
        // larger, and a disk that uses it would otherwise be parsed shifted.
        guard entrySize >= 128, entrySize <= 4096, entrySize % 8 == 0,
              entryCount > 0, entryCount <= Self.maxEntries,
              firstUsableLBA <= lastUsableLBA,
              entryLBA > 0 else { return nil }
    }

    /// How many bytes the whole entry array occupies.
    var entryBytes: UInt64 { UInt64(entryCount) * UInt64(entrySize) }

    /// Blocks the entry array spans, on a device of this block size.
    func entryBlocks(blockSize: UInt32) -> Int {
        let size = UInt64(blockSize)
        return Int((entryBytes + size - 1) / size)
    }

    /// Walk the partitions. `body` returns false to stop.
    ///
    /// `scratch` must hold the whole entry array — `entryBytes` rounded up to a
    /// block. That is 16 KB for a normal disk, which is worth reading in one go
    /// rather than a block at a time: this runs with one command in flight.
    ///
    /// The array's CRC is verified before anything is handed out, so a partly
    /// written table is refused rather than half believed.
    @discardableResult
    func forEachPartition<D: BlockDevice>(
        _ device: D, scratch: UnsafeMutableRawBufferPointer,
        _ body: (Partition) -> Bool
    ) -> Bool {
        let blocks = entryBlocks(blockSize: device.blockSize)
        let needed = blocks * Int(device.blockSize)
        guard scratch.count >= needed, let start = scratch.baseAddress,
              device.read(lba: entryLBA, count: blocks, into: start) else { return false }

        var crc = CRC32()
        crc.update(UnsafeRawBufferPointer(start: start, count: Int(entryBytes)))
        guard crc.value == entriesCRC else { return false }

        for index in 0..<Int(entryCount) {
            let at = start.advanced(by: index * Int(entrySize))
            guard let type = GUID(raw: at, count: 16),
                  let unique = GUID(raw: at.advanced(by: 16), count: 16) else { return false }
            let partition = Partition(
                index: index, type: type, unique: unique,
                firstLBA: at.loadUnaligned(fromByteOffset: 32, as: UInt64.self),
                lastLBA: at.loadUnaligned(fromByteOffset: 40, as: UInt64.self),
                attributes: at.loadUnaligned(fromByteOffset: 48, as: UInt64.self))
            guard partition.isUsed else { continue }
            if !body(partition) { return true }
        }
        return true
    }

    /// The partition with this unique GUID — what a `chainload=<uuid>;<path>`
    /// spec names.
    func partition<D: BlockDevice>(_ device: D, unique: GUID,
                                   scratch: UnsafeMutableRawBufferPointer) -> Partition? {
        var found: Partition? = nil
        forEachPartition(device, scratch: scratch) { partition in
            if partition.unique == unique { found = partition; return false }
            return true
        }
        return found
    }

    /// The first partition of a type — how you find *an* ESP when nobody named
    /// one. Ambiguous by construction on a disk with several, so the unique
    /// GUID is the better handle when it is known.
    func firstPartition<D: BlockDevice>(_ device: D, type: GUID,
                                        scratch: UnsafeMutableRawBufferPointer) -> Partition? {
        var found: Partition? = nil
        forEachPartition(device, scratch: scratch) { partition in
            if partition.type == type { found = partition; return false }
            return true
        }
        return found
    }
}

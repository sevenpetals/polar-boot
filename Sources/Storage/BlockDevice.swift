// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Something that can be read a block at a time.
//
// The bootloader needs exactly one thing from the disk: give me these sectors.
// Everything above this — GPT, FAT, finding the next stage — is arithmetic on
// bytes and has no business knowing whether they came from NVMe, from a region
// of RAM somebody uploaded over the serial port, or from a byte array in a unit
// test. So this is the seam, and it is deliberately the smallest one that works.
//
// Generic rather than `any`, the way `MachineEnvironment` is: Embedded Swift
// specialises it and nothing is boxed.
//
// There is no write. A bootloader reads; changing what is on the disk is an
// installer's job, and there is no installer here.

protocol BlockDevice {
    /// Bytes per logical block. 4096 on this machine's internal SSD — not the
    /// 512 that most code assumes, which is why nothing below this line is
    /// allowed to assume either.
    var blockSize: UInt32 { get }
    /// How many blocks there are, so a read past the end can be refused rather
    /// than returning whatever was in the buffer.
    var blockCount: UInt64 { get }
    /// Read `count` blocks starting at `lba` into `buffer`, which must have room
    /// for `count * blockSize` bytes. False means the read did not happen — the
    /// caller must not look at the buffer.
    func read(lba: UInt64, count: Int, into buffer: UnsafeMutableRawPointer) -> Bool
}

extension BlockDevice {
    /// Whether a range is inside the device at all. Every caller should ask
    /// before reading, so that "off the end" is a refusal and not a surprise.
    func contains(lba: UInt64, count: Int) -> Bool {
        count > 0 && lba < blockCount && UInt64(count) <= blockCount - lba
    }
}

/// A device backed by bytes already in memory.
///
/// This is what makes the whole stack above testable without hardware: the same
/// GPT and FAT code runs against a disk image in a unit test, against an image
/// uploaded to the machine over the serial port, and against NVMe, and cannot
/// tell the difference. Getting the parser right before the driver exists is
/// most of the work done at none of the risk.
struct BufferDevice: BlockDevice {
    let base: UnsafeRawPointer
    let bytes: UInt64
    let blockSize: UInt32

    init(_ base: UnsafeRawPointer, bytes: UInt64, blockSize: UInt32 = 512) {
        self.base = base
        self.bytes = bytes
        self.blockSize = blockSize
    }

    var blockCount: UInt64 { blockSize == 0 ? 0 : bytes / UInt64(blockSize) }

    func read(lba: UInt64, count: Int, into buffer: UnsafeMutableRawPointer) -> Bool {
        guard contains(lba: lba, count: count) else { return false }
        let offset = lba * UInt64(blockSize)
        let length = Int(UInt64(count) * UInt64(blockSize))
        buffer.copyMemory(from: base.advanced(by: Int(offset)), byteCount: length)
        return true
    }
}

/// A window onto part of another device, so a filesystem can be handed a
/// partition and never learn that it sits inside a disk.
///
/// Reads are clamped to the window: a filesystem with a corrupt size field
/// cannot walk out of its partition and start reading somebody else's.
struct PartitionDevice<Base: BlockDevice>: BlockDevice {
    let base: Base
    let firstLBA: UInt64
    let blockCount: UInt64

    var blockSize: UInt32 { base.blockSize }

    init(_ base: Base, firstLBA: UInt64, blockCount: UInt64) {
        self.base = base
        self.firstLBA = firstLBA
        self.blockCount = blockCount
    }

    func read(lba: UInt64, count: Int, into buffer: UnsafeMutableRawPointer) -> Bool {
        guard contains(lba: lba, count: count) else { return false }
        return base.read(lba: firstLBA + lba, count: count, into: buffer)
    }
}

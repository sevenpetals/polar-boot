// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// AArch64 Linux `Image` header (Documentation/arch/arm64/booting.rst) and
// the flattened device tree header we need to sanity-check a payload.
// Pure parsing over raw memory; shared with the host unit tests.

struct LinuxImageHeader {
    static let magic: UInt32 = 0x644d_5241          // "ARM\x64" little-endian
    let base: PhysicalAddress
    let textOffset: UInt64
    let imageSize: UInt64
    let flags: UInt64

    init?(at pa: PhysicalAddress) {
        let p = UnsafeRawPointer(bitPattern: UInt(pa.raw))!
        guard p.loadUnaligned(fromByteOffset: 0x38, as: UInt32.self) == Self.magic else { return nil }
        base = pa
        textOffset = p.loadUnaligned(fromByteOffset: 0x08, as: UInt64.self)
        imageSize = p.loadUnaligned(fromByteOffset: 0x10, as: UInt64.self)
        flags = p.loadUnaligned(fromByteOffset: 0x18, as: UInt64.self)
    }

    var isBigEndian: Bool { flags & 1 != 0 }
    /// 0 = unspecified, 1 = 4K, 2 = 16K, 3 = 64K
    var pageSizeCode: UInt64 { (flags >> 1) & 0x3 }
    /// Bit 3: image may be placed anywhere 2 MB aligned (text_offset ignored).
    var isRelocatable: Bool { flags & (1 << 3) != 0 }
    var entry: PhysicalAddress { base }
    var end: PhysicalAddress { base + imageSize }
}

struct DeviceTreeBlob {
    static let magic: UInt32 = 0xd00d_feed
    let base: PhysicalAddress
    let totalSize: UInt64

    init?(at pa: PhysicalAddress) {
        let p = UnsafeRawPointer(bitPattern: UInt(pa.raw))!
        guard p.loadUnaligned(fromByteOffset: 0, as: UInt32.self).byteSwapped == Self.magic else { return nil }
        base = pa
        totalSize = UInt64(p.loadUnaligned(fromByteOffset: 4, as: UInt32.self).byteSwapped)
    }
}

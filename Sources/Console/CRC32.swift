// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// CRC-32 (IEEE 802.3, reflected polynomial 0xEDB88320), bitwise. Pure;
// shared with the host unit tests. Matches zlib.crc32.

struct CRC32 {
    private var state: UInt32 = 0xffff_ffff

    init() {}

    mutating func update(_ byte: UInt8) {
        var c = state ^ UInt32(byte)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (c >> 1) ^ 0xedb8_8320 : c >> 1
        }
        state = c
    }

    mutating func update(_ bytes: UnsafeBufferPointer<UInt8>) {
        for b in bytes { update(b) }
    }

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        for b in bytes { update(b) }
    }

    /// Bytes that are zero where they are stored but must be counted — GPT's
    /// header CRC is computed with its own CRC field read as zero.
    mutating func update(zeros count: Int) {
        for _ in 0..<count { update(0) }
    }

    var value: UInt32 { ~state }

    static func of(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt32 {
        var c = CRC32()
        c.update(bytes)
        return c.value
    }
}

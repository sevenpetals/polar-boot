// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// A short device-tree name built on the stack: "asc-firmware@801b50000",
// "framebuffer@9e262c000", "core3". Embedded Swift has no String and no
// snprintf, and the names a loader has to invent are all of this shape — a
// literal, a number, sometimes both.
//
// Sixty-four bytes is more than twice the longest name in Apple's own tree.
// Going past it sets `isTruncated` rather than trapping: a caller that needs
// to care can ask, and one that does not still gets a valid, if short, name
// instead of a crash in the middle of a handover.

struct NameBuffer {
    static let capacity = 64

    private var storage: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)
    private(set) var count = 0
    private(set) var isTruncated = false

    init() { storage = (0, 0, 0, 0, 0, 0, 0, 0) }

    init(_ s: StaticString) {
        storage = (0, 0, 0, 0, 0, 0, 0, 0)
        append(s)
    }

    private mutating func put(_ byte: UInt8) {
        guard count < Self.capacity else { isTruncated = true; return }
        withUnsafeMutableBytes(of: &storage) { $0[count] = byte }
        count += 1
    }

    mutating func append(_ s: StaticString) {
        s.withUTF8Buffer { append($0) }
    }

    mutating func append(_ bytes: UnsafeBufferPointer<UInt8>) {
        for i in 0..<bytes.count { put(bytes[i]) }
    }

    /// Lower case, no padding — what `%lx` prints, which is what device tree
    /// unit addresses are spelled with.
    mutating func appendHex(_ value: UInt64) {
        if value == 0 { put(UInt8(ascii: "0")); return }
        var digits = 0
        var v = value
        while v != 0 { digits += 1; v >>= 4 }
        for i in stride(from: digits - 1, through: 0, by: -1) {
            let nibble = UInt8((value >> (UInt64(i) * 4)) & 0xf)
            put(nibble < 10 ? UInt8(ascii: "0") + nibble : UInt8(ascii: "a") + nibble - 10)
        }
    }

    mutating func appendDecimal(_ value: UInt64) {
        if value == 0 { put(UInt8(ascii: "0")); return }
        var scale: UInt64 = 1
        while value / scale >= 10 { scale *= 10 }
        var v = value
        while scale > 0 {
            put(UInt8(ascii: "0") + UInt8(v / scale))
            v %= scale
            scale /= 10
        }
    }

    /// The bytes, for the duration of the call only.
    func withBuffer<R>(_ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        withUnsafeBytes(of: storage) { raw in
            body(UnsafeBufferPointer(start: raw.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                     count: count))
        }
    }
}

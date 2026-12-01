// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// A GUID, in the mixed-endian form GPT stores and the textual form people type.
//
// The layout is the trap. A GUID on disk is *not* sixteen big-endian bytes and
// it is *not* sixteen little-endian bytes: the first three fields are
// little-endian and the last two are byte order as written. So the partition
// that prints as
//
//     C12A7328-F81F-11D2-BA4B-00A0C93EC93B
//
// is stored as `28 73 2a c1 1f f8 d2 11 ba 4b 00 a0 c9 3e c9 3b`. Comparing raw
// bytes against a parsed string without honouring that finds nothing, and
// finding nothing looks exactly like "the partition is not there".

struct GUID: Equatable {
    /// The sixteen bytes exactly as they sit on disk.
    var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)

    init() {
        bytes = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    }

    /// From sixteen bytes of on-disk layout.
    init?(raw: UnsafeRawPointer, count: Int) {
        guard count >= 16 else { return nil }
        self.init()
        withUnsafeMutableBytes(of: &bytes) { out in
            out.copyMemory(from: UnsafeRawBufferPointer(start: raw, count: 16))
        }
    }

    /// Swift synthesises tuple equality only up to six elements, and this is
    /// sixteen, so the comparison is written out.
    static func == (a: GUID, b: GUID) -> Bool {
        withUnsafeBytes(of: a.bytes) { left in
            withUnsafeBytes(of: b.bytes) { right in
                for i in 0..<16 where left[i] != right[i] { return false }
                return true
            }
        }
    }

    var isZero: Bool {
        withUnsafeBytes(of: bytes) { raw in
            for byte in raw where byte != 0 { return false }
            return true
        }
    }

    private func byte(_ index: Int) -> UInt8 {
        withUnsafeBytes(of: bytes) { $0[index] }
    }

    /// Parse the textual form, with or without dashes, either case.
    ///
    /// Returns nil rather than a partly-parsed value: a GUID that is nearly
    /// right selects the wrong partition, which is worse than selecting none.
    static func parse(_ text: UnsafeBufferPointer<UInt8>) -> GUID? {
        // The digits, in the order they are written.
        var digits = [UInt8]()
        digits.reserveCapacity(32)
        for character in text {
            if character == UInt8(ascii: "-") { continue }
            guard let value = hexDigit(character) else { return nil }
            digits.append(value)
        }
        guard digits.count == 32 else { return nil }

        var written = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 {
            written[i] = digits[i * 2] << 4 | digits[i * 2 + 1]
        }
        // Mixed-endian: the first three fields are byte-swapped on disk, the
        // last two are not.
        var guid = GUID()
        withUnsafeMutableBytes(of: &guid.bytes) { out in
            out[0] = written[3]; out[1] = written[2]
            out[2] = written[1]; out[3] = written[0]
            out[4] = written[5]; out[5] = written[4]
            out[6] = written[7]; out[7] = written[6]
            for i in 8..<16 { out[i] = written[i] }
        }
        return guid
    }

    static func parse(_ text: StaticString) -> GUID? {
        text.withUTF8Buffer { parse($0) }
    }

    private static func hexDigit(_ character: UInt8) -> UInt8? {
        switch character {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return character - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return character - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return character - UInt8(ascii: "A") + 10
        default: return nil
        }
    }

    /// Write the textual form into `out`, which needs 36 bytes. Returns how many
    /// were written, so this works where there is no String.
    @discardableResult
    func format(into out: UnsafeMutableBufferPointer<UInt8>) -> Int {
        guard out.count >= 36 else { return 0 }
        // The inverse of `parse`'s shuffle.
        let order: [Int] = [3, 2, 1, 0, -1, 5, 4, -1, 7, 6, -1, 8, 9, -1,
                            10, 11, 12, 13, 14, 15]
        var at = 0
        for index in order {
            if index < 0 {
                out[at] = UInt8(ascii: "-")
                at += 1
                continue
            }
            let value = byte(index)
            out[at] = Self.hexCharacter(value >> 4)
            out[at + 1] = Self.hexCharacter(value & 0xf)
            at += 2
        }
        return at
    }

    private static func hexCharacter(_ nibble: UInt8) -> UInt8 {
        nibble < 10 ? UInt8(ascii: "0") + nibble
                    : UInt8(ascii: "A") + (nibble - 10)
    }

    /// The EFI system partition's type. m1n1 matches on a partition's *unique*
    /// GUID, which is what PARTUUID means, but the type is how you find the ESP
    /// when nobody told you which one it is.
    static let efiSystem = GUID.parse("C12A7328-F81F-11D2-BA4B-00A0C93EC93B")!
}

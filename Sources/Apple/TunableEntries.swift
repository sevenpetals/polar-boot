// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Reading Apple's tunables, as opposed to applying them.
//
// A tunable is a read-modify-write somewhere in a device's register window,
// and Apple ships lists of them per machine because the silicon needs
// per-part correction before a block will work. There are two encodings in
// the ADT and they disagree about everything except that intent:
//
//   24 bytes  u32 offset, u32 size (in *bytes*), u64 mask, u64 value
//   12 bytes  u32 offset:24 | size:8 (in *bits*), u32 mask, u32 value
//   24 bytes  u64 offset, u64 mask, u64 value          ("triple64")
//
// The third one is the trap: it is also 24 bytes, so a length check cannot
// tell it from the first, and decoding it as the first yields size 0 for every
// entry — which `apply` silently skips, so a whole tunable goes missing with no
// message. Only two properties use it on the J813 (`tunable_ATC_LINK_REGS` and
// `tunable_AUSBC_BULK_FABRIC`); `USBTunables` records which encoding each name
// uses rather than guessing from the bytes.
//
// The decode lives here, apart from the writing, for two reasons. One is that
// half the users do not write registers at all — the ATC PHY's tunables are
// copied into the device tree as `<offset, mask, value>` triples for a driver
// to apply later, which is a pure transformation of Apple's bytes. The other
// is that this way it can be tested on a host, where there are no registers.

enum Tunables {
    /// One read-modify-write: `(old & ~mask) | value` at `base + offset`.
    struct Entry {
        let offset: UInt64
        let mask: UInt64
        let value: UInt64
        /// How wide the register is. The 12-byte form states it in bits and
        /// only ever says 32; the 24-byte form says 1, 2, 4 or 8 bytes.
        let sizeBytes: Int
    }

    static let wideEntrySize = 24
    static let atcEntrySize = 12
    static let triple64EntrySize = 24

    static func count(_ property: ADTProperty) -> Int { property.length / wideEntrySize }

    /// The 24-byte form. Stops early if `body` returns false.
    static func forEachWide(_ property: ADTProperty, _ body: (Entry) -> Bool) {
        for i in 0..<(property.length / wideEntrySize) {
            guard let offset = property.u32(at: i * 6),
                  let size = property.u32(at: i * 6 + 1),
                  let mask = property.u64(at: i * 3 + 1),
                  let value = property.u64(at: i * 3 + 2) else { return }
            if !body(Entry(offset: UInt64(offset), mask: mask, value: value,
                           sizeBytes: Int(size))) { return }
        }
    }

    /// The ATC PHY's 12-byte form. The offset shares its word with the size,
    /// which is why this one needs a decoder at all.
    static func forEachATC(_ property: ADTProperty, _ body: (Entry) -> Bool) {
        for i in 0..<(property.length / atcEntrySize) {
            guard let packed = property.u32(at: i * 3),
                  let mask = property.u32(at: i * 3 + 1),
                  let value = property.u32(at: i * 3 + 2) else { return }
            let entry = Entry(offset: UInt64(packed & 0x00ff_ffff),
                              mask: UInt64(mask), value: UInt64(value),
                              sizeBytes: Int(packed >> 24) / 8)
            if !body(entry) { return }
        }
    }

    /// The `{u64 offset, u64 mask, u64 value}` form. Every entry it can express
    /// is a 32-bit register, so `sizeBytes` is reported as 4.
    static func forEachTriple64(_ property: ADTProperty, _ body: (Entry) -> Bool) {
        for i in 0..<(property.length / triple64EntrySize) {
            guard let offset = property.u64(at: i * 3),
                  let mask = property.u64(at: i * 3 + 1),
                  let value = property.u64(at: i * 3 + 2) else { return }
            if !body(Entry(offset: offset, mask: mask, value: value, sizeBytes: 4)) { return }
        }
    }

    /// `FIELD_PREP`: a value shifted up into the field its mask describes.
    static func place(_ value: UInt64, in mask: UInt32) -> UInt32 {
        guard mask != 0 else { return 0 }
        var shift: UInt32 = 0
        while (mask >> shift) & 1 == 0 { shift += 1 }
        return UInt32(truncatingIfNeeded: value << UInt64(shift)) & mask
    }
}

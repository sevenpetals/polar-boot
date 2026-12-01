// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// ADT access-filter rows for the t8110 DART generation. Kept separate from
// MMIO so a malformed last row is rejected before any permission is changed.
// Layout reference: MIT m1n1 4184923, src/dapf.c. J813 live ADT: nine 52-byte
// rows. The filter's inclusive end reads back with bits 1:0 set on this chip.
struct DAPFTable {
    struct Entry {
        let start: UInt64
        let end: UInt64
        let control: UInt32
        let flags: UInt32
        let permissions: UInt32

        func matches(start actualStart: UInt64, end actualEnd: UInt64,
                     control actualControl: UInt32, flags actualFlags: UInt32,
                     permissions actualPermissions: UInt32) -> Bool {
            actualStart == start && actualEnd == (end | 3)
                && actualControl == control && actualFlags == flags
                && actualPermissions == permissions
        }
    }

    let property: ADTProperty
    let stride: Int
    var count: Int { property.length / stride }

    init?(_ property: ADTProperty, windowSize: UInt64) {
        guard property.length > 0 else { return nil }
        // Prefer the common packed form when both divide the length.
        if property.length % 52 == 0 { stride = 52 }
        else if property.length % 56 == 0 { stride = 56 }
        else { return nil }
        self.property = property
        guard UInt64(count) <= windowSize / 0x40 else { return nil }
        for i in 0..<count {
            let offset = i * stride
            let e = entry(i)
            guard e.start <= e.end, e.start & 3 == 0,
                  property.bytes[offset + 49] <= 15,
                  property.bytes[offset + 50] <= 15 else { return nil }
        }
    }

    private func word(_ offset: Int, _ size: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<size { value |= UInt64(property.bytes[offset + i]) << (i * 8) }
        return value
    }

    func entry(_ index: Int) -> Entry {
        let offset = index * stride
        return Entry(start: word(offset, 8), end: word(offset + 8, 8),
                     control: UInt32(property.bytes[offset + 49]) << 4
                         | UInt32(property.bytes[offset + 50]),
                     flags: UInt32(word(offset + 24, 4)),
                     permissions: UInt32(word(offset + 16, 4)))
    }
}

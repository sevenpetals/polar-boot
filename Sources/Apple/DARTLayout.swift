// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The DART's shape, without the DART: which generation a `compatible` names,
// where its registers are, how an IOVA splits into table indices and how a
// descriptor is encoded. Pure arithmetic, so the host unit tests can check it
// against the numbers m1n1 and the kext were read with — `DART.swift` is the
// part that touches memory and cannot be built on the host.
//
// Two register layouts exist. t8020 (M1) and t6000 (M1 Pro/Max) share one, with
// four TTBRs per stream selected by IOVA[39:36]. t8110 (A15, M2 and everything
// since, t8120 included) is a redesign: one TTBR per stream, TCR at 0x1000,
// TTBR at 0x1400, a TLB command register instead of stream select, and an
// optional extra table level. The ADT calls every t8120 DART `dart,t8110`, and
// that is correct — the registers really are the t8110 ones.
//
// **What a "level" is on t8110.** m1n1's dart8110.py, which is the model this
// follows, walks TTBR → L1[35:25] → L2[24:14] → page by default: a 36-bit IOVA,
// the same two tables t8020 has behind each of its four TTBRs. `TCR.FOUR_LEVELS`
// (bit 3, per stream; "not supported on hwrev 1", so A15 and M2 do not have it)
// puts a third table in front, indexed by IOVA[46:36], for a 47-bit IOVA.
// Every t8120 DART has `vm-base = 0x10000000000` (2^40), which is not
// addressable with two tables — so on t8120 the top table is expected to be in
// use, but **the truth is the TCR bit and it is read, not assumed**. The three
// table levels are CT/ST/PT; the hardware error register calls their
// entries CTE/STE/PTE. Same tables.

enum DARTKind: Equatable {
    case t8020, t6000, t8110, gen3

    var name: StaticString {
        switch self {
        case .t8020: return "t8020"
        case .t6000: return "t6000"
        case .t8110: return "t8110"
        case .gen3: return "gen3"
        }
    }

    /// Streams (stream IDs) the controller supports.
    var streamCount: Int {
        switch self {
        case .t8020: return 16
        case .t6000: return 32
        case .t8110, .gen3: return 256
        }
    }

    /// t8110 and gen3 (t8152/M6) share the redesigned register layout — one TTBR
    /// per stream, TCR at 0x1000, TTBR at 0x1400, the optional third table level.
    /// gen3 differs only in where TLB invalidation lives (see `invalidate`).
    var redesigned: Bool { self == .t8110 || self == .gen3 }

    // MARK: registers

    var tcrOffset: UInt { redesigned ? 0x1000 : 0x100 }
    var ttbrOffset: UInt { redesigned ? 0x1400 : 0x200 }
    /// TTBRs per stream. t8020/t6000 select one by IOVA[39:36]; t8110/gen3 have one.
    var ttbrCount: Int { redesigned ? 1 : 4 }
    var ttbrValidBit: UInt32 { redesigned ? 1 << 0 : 1 << 31 }
    /// The address field of a TTBR: t8110/gen3 `ADDR` is [29:2], t8020 is [30:0].
    var ttbrAddressMask: UInt32 { redesigned ? 0x3fff_fffc : 0x7fff_ffff }
    /// Both hold the table's address >> 12. t8110's field is documented as
    /// "[29:2] = PA >> 14", which is the same bits: PA >> 14 placed at bit 2
    /// is PA >> 12 with the two low bits clear, and a 16 KiB-aligned table has
    /// them clear anyway; decoding back is `(word << 12) & ~0x3fff`.
    var ttbrShift: UInt64 { 12 }
    /// Bits of a descriptor holding the next address, and how the address is
    /// scaled into them. Two formats (m1n1 `dart.c`):
    ///
    /// - t8020: `OFFSET` is [39:14] and holds PA[39:14] in place — the page
    ///   address, masked. 40-bit physical addresses.
    /// - t6000 and t8110: `OFFSET` is [39:10] and holds **PA >> 14** starting
    ///   at bit 10 (`FIELD_PREP(GENMASK(39, 10), paddr >> 14)`; dart8110.py
    ///   `PTE.OFFSET = 37, 10` with `OFFSET = addr >> PAGE_BITS`). That is the
    ///   page address shifted right by 4: 30 bits of page number, so a 44-bit
    ///   physical address fits.
    ///
    /// The scaling is not optional. The J813 (M5) puts RAM at 2^40, and a
    /// t8110 entry written in place there loses bit 40: the L2 table at
    /// 0x10005108000 became 0x5108001, the walk dereferenced it and the
    /// machine took a data abort. USB DARTs work on that
    /// machine because they shift.
    var pteAddressMask: UInt64 { self == .t8020 ? 0x0000_00ff_ffff_c000 : 0x0000_00ff_ffff_fc00 }
    var pteAddressShift: UInt64 { self == .t8020 ? 0 : 4 }
    var translateEnableBit: UInt32 { redesigned ? 1 << 0 : 1 << 7 }
    /// TCR bit that says the stream is in bypass.
    var bypassBit: UInt32 { redesigned ? 1 << 1 : 1 << 8 }
    /// TCR bit that bypasses the DAPF (the access filter) as well. m1n1 hands
    /// a stream back with both set (`tcr_disabled`).
    var bypassDAPFBit: UInt32 { redesigned ? 1 << 2 : 1 << 12 }
    /// t8110/gen3 only: a third table, indexed by IOVA[46:36], in front of the two.
    var fourLevelsBit: UInt32 { redesigned ? 1 << 3 : 0 }
    /// The error status register, and the two halves of the faulting address.
    var errorOffset: UInt { redesigned ? 0x100 : 0x40 }
    var errorAddressLow: UInt { redesigned ? 0x170 : 0x50 }
    var errorAddressHigh: UInt { redesigned ? 0x174 : 0x54 }
    /// t8110/gen3: `REG_PROTECT`, bit 0 locks TCR and TTBR. t8020: `CONFIG` bit 15.
    var lockOffset: UInt { redesigned ? 0x200 : 0x60 }
    var lockBit: UInt32 { redesigned ? 1 << 0 : 1 << 15 }

    /// Leaf flags m1n1 uses: the whole sub-page range enabled, sub-page
    /// protection off (t8020 has a bit for that), valid.
    var leafFlags: UInt64 { self == .t8020 ? (0xfff << 40) | (1 << 1) | 1 : (0xfff << 40) | 1 }

    /// t8110: `ENABLE_STREAMS` is eight words of 32 bits from 0xc00.
    static func enableStreamsOffset(_ stream: Int) -> UInt { 0xc00 + UInt(stream >> 5) * 4 }
    static func disableStreamsOffset(_ stream: Int) -> UInt { 0xc20 + UInt(stream >> 5) * 4 }

    /// t8110 `TLB_OP` (0x80): bit 31 busy, [10:8] the operation, [7:0] the stream.
    static let tlbOperationOffset: UInt = 0x80
    static let tlbBusyBit: UInt32 = 1 << 31
    static func tlbFlushStream(_ stream: Int) -> UInt32 { UInt32(1 << 8) | UInt32(stream & 0xff) }
    static let tlbFlushAll: UInt32 = 0

    /// gen3 (t8152/M6): TLB invalidation moved off the single 0x80 op register to
    /// a per-stream aperture the ADT names `tlbi-aperture-offset` (0x700). Each
    /// stream has its own command slot; writing the flush there invalidates it.
    /// The register map is otherwise t8110 (confirmed live on dart-disp0/dart-sio).
    static let tlbiApertureOffset: UInt = 0x700
    static func tlbiApertureStream(_ stream: Int) -> UInt { tlbiApertureOffset + UInt(stream) * 4 }

    /// The TTBR word for a table at `pa`.
    func ttbrValue(for pa: UInt64) -> UInt32 {
        ttbrValidBit | (UInt32(truncatingIfNeeded: pa >> ttbrShift) & ttbrAddressMask)
    }
    /// The table a TTBR word points at, nil when the entry is not valid.
    func ttbrTable(_ v: UInt32) -> UInt64? {
        guard v & ttbrValidBit != 0 else { return nil }
        return UInt64(v & ttbrAddressMask) << ttbrShift
    }
    /// A non-leaf entry pointing at the table at `pa`.
    func tableEntry(for pa: UInt64) -> UInt64 { ((pa >> pteAddressShift) & pteAddressMask) | 1 }
    /// A leaf mapping the page at `pa`.
    func leafEntry(for pa: UInt64) -> UInt64 { ((pa >> pteAddressShift) & pteAddressMask) | leafFlags }
    /// The page or table address an entry holds.
    func next(_ entry: UInt64) -> UInt64 { (entry & pteAddressMask) << pteAddressShift }
    static func isValid(_ entry: UInt64) -> Bool { entry & 1 != 0 }
}

/// How an IOVA splits. 16 KiB pages; every table is one page of 2048 entries.
enum DARTTables {
    static let pageSize: UInt64 = 0x4000
    static let entriesPerTable = 2048

    /// t8020/t6000: which of the four TTBRs.
    static func ttbrIndex(_ iova: UInt64) -> Int { Int((iova >> 36) & 0xf) }
    /// t8110 with `FOUR_LEVELS`: the entry in the table the TTBR points at.
    static func topIndex(_ iova: UInt64) -> Int { Int((iova >> 36) & 0x7ff) }
    /// The two levels every kind has.
    static func level1Index(_ iova: UInt64) -> Int { Int((iova >> 25) & 0x7ff) }
    static func level2Index(_ iova: UInt64) -> Int { Int((iova >> 14) & 0x7ff) }

    /// The IOVA a set of indices stands for. `top` is the TTBR number on
    /// t8020 and the top-table index on a four-level t8110 stream; both sit
    /// at bit 36.
    static func iova(top: Int, level1: Int, level2: Int) -> UInt64 {
        UInt64(top) << 36 | UInt64(level1) << 25 | UInt64(level2) << 14
    }

    /// Widest IOVA a stream can express: 40 bits behind four TTBRs, 36 behind
    /// one, 47 with the extra level.
    static func iovaBits(kind: DARTKind, fourLevels: Bool) -> Int {
        switch kind {
        case .t8020, .t6000: return 40
        case .t8110, .gen3: return fourLevels ? 47 : 36
        }
    }
}

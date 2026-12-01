// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The power manager's device table, without the power manager: how a
// `devices` entry is laid out and how it names its power-state register.
// Pure, so the host tests can check the decoding against entries copied out
// of real trees; `PMGR.swift` is the part that reads the registers.
//
// Every entry is 48 bytes (m1n1's `struct pmgr_device`, src/pmgr.c):
//
//   0     flags            0x10 = virtual (no register, follows its parents)
//   4..7  parents          two u16 ids, 0 for none
//   10    addr_offset      ps-regs form: slot within the register block, × 8
//   11    psreg_idx        ps-regs form: which `ps-regs` triple
//   16..19 group/offset    ps-groups form: [23:0] byte offset, [31:24] which
//                          `ps-groups` triple
//   26..27 id              what `clock-gates` / `power-gates` refer to
//   32..47 name            NUL-padded
//
// Two SoC generations, two ways of finding the register. t8103 carries
// `ps-regs`, u32 triples of (pmgr `reg` index, byte offset, ...), and a
// device is triple[psreg_idx] + addr_offset × 8. t8142 (and t8122 on) has no
// `ps-regs` at all: `ps-groups` is the same triple shape and a device is
// triple[group] + offset, with bytes 10 and 11 zero throughout. That is
// m1n1's `pmgr_use_group_and_offset`, chosen the same way — by which
// property the tree has.

enum PMGRAddressing: Equatable {
    case psRegs
    case psGroups
    /// t8152/M6 `pmgr2,arch`. Same register math as `.psGroups` — an entry's
    /// word at 16 is `[23:0]` byte offset and `[31:24]` a **ps-groups group
    /// index** (NOT a reg window: window = ps-groups[byte19].reg_idx, so t8152
    /// group 2 -> reg[48], e.g. GFX at reg[48]+0x440). What differs from classic
    /// is only *where* the tables live — the `devices` and `ps-groups` are on the
    /// sibling `/arm-io/pmgr-child` node (`pmgr2,t8152`), whose `reg` are the
    /// windows — and that device nodes carry no `clock-gates` id, so a node is
    /// matched to its entry by name.
    case pmgr2

    var name: StaticString {
        switch self {
        case .psRegs: return "ps-regs"
        case .psGroups: return "ps-groups"
        case .pmgr2: return "pmgr2"
        }
    }
}

struct PMGRTable {
    static let entrySize = 48
    static let virtualFlag: UInt8 = 0x10

    let devices: ADTProperty
    /// `ps-regs` or `ps-groups`, whichever the tree carries; nil for `pmgr2`,
    /// which encodes the window index in the device entry itself.
    let psTable: ADTProperty?
    let addressing: PMGRAddressing

    var deviceCount: Int { devices.length / Self.entrySize }

    func byte(_ index: Int, _ offset: Int) -> UInt8 {
        devices.bytes[index * Self.entrySize + offset]
    }
    private func u16(_ index: Int, _ offset: Int) -> UInt16 {
        UInt16(byte(index, offset)) | UInt16(byte(index, offset + 1)) << 8
    }

    func id(_ index: Int) -> UInt16 { u16(index, 26) }
    func isVirtual(_ index: Int) -> Bool { byte(index, 0) & Self.virtualFlag != 0 }
    /// The two power domains above this one; zero means none.
    func parents(_ index: Int) -> (UInt16, UInt16) { (u16(index, 4), u16(index, 6)) }

    func name(_ index: Int) -> UnsafeBufferPointer<UInt8> {
        let b = devices.bytes
        let start = index * Self.entrySize + 32
        var n = 0
        while n < 16 && b[start + n] != 0 { n += 1 }
        return UnsafeBufferPointer(rebasing: b[start..<(start + n)])
    }

    func index(ofID wanted: UInt16) -> Int? {
        for i in 0..<deviceCount where id(i) == wanted { return i }
        return nil
    }

    /// The device whose name equals `wanted` (ASCII, case-insensitive) — how a
    /// node is matched to its entry under `pmgr2`, where nodes carry no gate id.
    func index(ofName wanted: UnsafeBufferPointer<UInt8>) -> Int? {
        func upper(_ c: UInt8) -> UInt8 { (c >= 0x61 && c <= 0x7a) ? c &- 0x20 : c }
        for i in 0..<deviceCount {
            let n = name(i)
            guard n.count == wanted.count else { continue }
            var same = true
            for k in 0..<n.count where upper(n[k]) != upper(wanted[k]) { same = false; break }
            if same { return i }
        }
        return nil
    }

    /// Where a device's power-state register is: which of pmgr's own `reg`
    /// windows, and the byte offset into it. nil for an index past the
    /// table or a triple past the ps table (m1n1 prints "out of bounds").
    func register(ofDevice index: Int) -> (window: Int, offset: UInt64)? {
        guard index < deviceCount else { return nil }
        let within = UInt64(byte(index, 16)) | UInt64(byte(index, 17)) << 8 | UInt64(byte(index, 18)) << 16
        let triple: Int
        let slot: UInt64
        switch addressing {
        case .psRegs:
            triple = Int(byte(index, 11))
            slot = UInt64(byte(index, 10)) << 3
        case .psGroups, .pmgr2:
            // Both index a `ps-groups` triple by byte 19 and add a 24-bit byte
            // offset. pmgr2's byte 19 is a GROUP index, NOT the reg window: the
            // window is ps-groups[byte19].reg_idx (e.g. t8152 group 2 -> reg 48,
            // GFX at reg[48]+0x440), so it must go through the same indirection.
            triple = Int(byte(index, 19))
            slot = within
        }
        guard let ps = psTable, let window = ps.u32(at: triple * 3), let base = ps.u32(at: triple * 3 + 1) else { return nil }
        return (Int(window), UInt64(base) &+ slot)
    }
}

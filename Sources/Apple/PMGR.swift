// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Apple power manager. Every block on the fabric sits behind a power state
// register, and reading a block that is gated does not abort — it hangs.
// So before touching a device's registers, ask here.
//
// The device tree carries two tables in /arm-io/pmgr:
//   ps-regs   u32 triples: which of pmgr's own `reg` windows, and an offset
//             (`ps-groups` on t8142, same shape, addressed differently)
//   devices   48-byte entries, the ones we need being where the ps register
//             is, the id other nodes refer to, and a name — `PMGRTable.swift`
// A device node names its gates in `clock-gates`, low 16 bits being the id.
// Layout follows m1n1's src/pmgr.c.
//
// pmgr's own `reg` is not four windows: the J313 has three, the J813 has
// fifty-four and its third ps-group points at the forty-ninth. So a window is
// looked up in the tree by index when a device asks, not copied out up front.

import _Volatile

struct PMGR {
    static let entrySize = PMGRTable.entrySize
    static let active: UInt32 = 0xf
    /// The block's own state is in bits 7:4, but a device can be "on" while
    /// the domain above it is gated — and touching it then still hangs.
    static let parentOff: UInt32 = 1 << 11
    /// A virtual entry has no register of its own: its power is whatever its
    /// parents have. Every DART's gate turns out to be one of these.
    static let virtualFlag: UInt8 = PMGRTable.virtualFlag

    let table: PMGRTable
    /// The tree and the pmgr node, for resolving a `reg` window on demand.
    let adt: ADT
    let node: ADT.Node
    /// The node whose `reg` holds the power-state windows. Same as `node` for
    /// classic pmgr; the `pmgr-child` node under `pmgr2,arch`.
    let regNode: ADT.Node
    let armIO: ADT.Node
    /// pmgr2 matches a device node to its table entry by name, not a gate id.
    var byName: Bool { table.addressing == .pmgr2 }

    static func discover(_ adt: ADT, armIO: ADT.Node) -> PMGR? {
        guard let node = adt.node(atPath: "arm-io/pmgr") else { return nil }
        // Classic: the `devices` + `ps-regs`/`ps-groups` tables live on the pmgr
        // node. `ps-regs` if present, else `ps-groups`.
        if let devs = adt.property(node, "devices") {
            let table: PMGRTable
            if let ps = adt.property(node, "ps-regs"), ps.length > 0 {
                table = PMGRTable(devices: devs, psTable: ps, addressing: .psRegs)
            } else if let pg = adt.property(node, "ps-groups"), pg.length > 0 {
                table = PMGRTable(devices: devs, psTable: pg, addressing: .psGroups)
            } else {
                return nil
            }
            return PMGR(table: table, adt: adt, node: node, regNode: node, armIO: armIO)
        }
        // pmgr2,arch (t8152/M6): the pmgr node has no tables; the `devices` table
        // and the `reg` windows are on the `pmgr-child` node (`pmgr2,t8152`).
        if let child = adt.node(atPath: "arm-io/pmgr-child"),
           let devs = adt.property(child, "devices"), devs.length >= PMGRTable.entrySize,
           let psg = adt.property(child, "ps-groups"), psg.length >= 12 {
            // pmgr2 keeps a `ps-groups` triple table on pmgr-child; a device's
            // window comes from ps-groups[byte19].reg_idx, and the reg windows
            // are pmgr-child's own `reg` (regNode = child).
            let table = PMGRTable(devices: devs, psTable: psg, addressing: .pmgr2)
            return PMGR(table: table, adt: adt, node: node, regNode: child, armIO: armIO)
        }
        return nil
    }

    /// The table entries a node's power depends on: matched by name under pmgr2,
    /// or by the `clock-gates` ids the node lists on classic pmgr.
    private func indices(forNode node: ADT.Node, _ body: (Int) -> Void) -> Bool {
        if byName {
            guard let at = table.index(ofName: adt.name(of: node)) else { return false }
            body(at)
            return true
        }
        guard let gates = adt.property(node, "clock-gates"), gates.length >= 4 else { return false }
        var i = 0
        var seen = false
        while let id = gates.u32(at: i) {
            i += 1
            if let at = index(ofID: UInt16(truncatingIfNeeded: id)) { body(at); seen = true }
        }
        return seen
    }

    var addressing: PMGRAddressing { table.addressing }
    var deviceCount: Int { table.deviceCount }
    func isVirtual(_ index: Int) -> Bool { table.isVirtual(index) }
    /// The two power domains above this one; zero means none.
    func parents(_ index: Int) -> (UInt16, UInt16) { table.parents(index) }
    func name(_ index: Int) -> UnsafeBufferPointer<UInt8> { table.name(index) }
    func index(ofID wanted: UInt16) -> Int? { table.index(ofID: wanted) }
    func index(ofName wanted: UnsafeBufferPointer<UInt8>) -> Int? { table.index(ofName: wanted) }

    /// Address of a device's power state register: the pmgr `reg` window the
    /// table names, resolved through arm-io, plus the offset into it.
    func address(ofDevice index: Int) -> UInt64? {
        guard let (window, offset) = table.register(ofDevice: index),
              let (r, _) = adt.reg(regNode, index: window) else { return nil }
        return adt.resolve(r, through: armIO) &+ offset
    }

    /// The whole power state register.
    func status(ofDevice index: Int) -> UInt32? {
        guard let addr = address(ofDevice: index) else { return nil }
        return VolatileMappedRegister<UInt32>(unsafeBitPattern: UInt(addr)).load()
    }

    /// Current power state: 0xf is fully on.
    func state(ofDevice index: Int) -> UInt32? {
        guard let v = status(ofDevice: index) else { return nil }
        return (v >> 4) & 0xf
    }

    // MARK: - turning things on

    /// m1n1's `pmgr_set_mode`: clear the bits that would let the hardware gate
    /// this block behind our back, ask for a state, and wait for the block to
    /// report it. Returns false on timeout, which means the block did not come
    /// up and nothing downstream should believe a register read from it.
    func setMode(ofDevice index: Int, target: UInt32) -> Bool {
        guard let addr = address(ofDevice: index) else { return false }
        let register = VolatileMappedRegister<UInt32>(unsafeBitPattern: UInt(addr))
        let clear: UInt32 = Self.autoEnable | Self.wasClockGated | Self.wasPowerGated | 0xf
        register.store((register.load() & ~clear) | (target & 0xf))
        let deadline = Timer.now &+ Timer.ticks(milliseconds: 10)
        while Timer.now < deadline {
            if (register.load() >> 4) & 0xf == target & 0xf { return true }
        }
        return false
    }

    /// m1n1's `pmgr_set_mode_recursive`. Turning a block on means turning on
    /// everything it hangs off first, so the order is parents then self;
    /// turning it off is this block alone, because whatever is above it may
    /// have other children. A virtual entry has no register of its own and only
    /// its parents matter.
    @discardableResult
    func setPower(ofDevice device: Int, on: Bool, depth: Int = 0) -> Bool {
        guard depth < 8, device < deviceCount else { return false }
        let target: UInt32 = on ? Self.active : 0
        if !on, !isVirtual(device) {
            guard setMode(ofDevice: device, target: target) else { return false }
        }
        if on {
            let (first, second) = parents(device)
            if first != 0, let at = index(ofID: first) {
                guard setPower(ofDevice: at, on: on, depth: depth + 1) else { return false }
            }
            if second != 0, let at = index(ofID: second) {
                guard setPower(ofDevice: at, on: on, depth: depth + 1) else { return false }
            }
        }
        if on, !isVirtual(device) {
            guard setMode(ofDevice: device, target: target) else { return false }
        }
        return true
    }

    /// Every device an ADT node names in its `clock-gates`, the way m1n1's
    /// `pmgr_adt_power_enable` does it: a node is on when all of them are.
    @discardableResult
    func setPower(_ adt: ADT, _ node: ADT.Node, on: Bool) -> Bool {
        var ok = true
        let found = indices(forNode: node) { at in
            if !setPower(ofDevice: at, on: on) { ok = false }
        }
        return found && ok
    }

    static let autoEnable: UInt32 = 1 << 28
    static let wasClockGated: UInt32 = 1 << 9
    static let wasPowerGated: UInt32 = 1 << 8

    /// On, and reachable: its own state active with no gate above it. A
    /// virtual entry has no state of its own, so the answer is its parents'.
    func isReachable(ofDevice device: Int, depth: Int = 0) -> Bool? {
        guard depth < 8 else { return nil }
        if isVirtual(device) {
            let (a, b) = parents(device)
            var sawParent = false
            for pid in [a, b] where pid != 0 {
                guard let pi = index(ofID: pid), let ok = isReachable(ofDevice: pi, depth: depth + 1) else {
                    return nil
                }
                sawParent = true
                if !ok { return false }
            }
            return sawParent ? true : nil
        }
        guard let v = status(ofDevice: device) else { return nil }
        return (v >> 4) & 0xf == Self.active && v & Self.parentOff == 0
    }

    /// Are all of a node's gates on? nil when the node names none, which is
    /// how the device tree describes something with no gate of its own.
    func isPowered(_ adt: ADT, _ node: ADT.Node) -> Bool? {
        var result: Bool? = nil
        var allOn = true
        let found = indices(forNode: node) { idx in
            switch isReachable(ofDevice: idx) {
            case .some(true): result = true
            case .some(false): allOn = false; result = false
            case nil: if result == nil { result = nil }
            }
        }
        guard found else { return nil }
        return allOn ? result : false
    }

    /// Print a node's gates, following the chain of domains above them.
    func describe(_ adt: ADT, _ node: ADT.Node) {
        var last = -1
        let found = indices(forNode: node) { idx in
            if idx == last { return }                   // the tree repeats gates
            last = idx
            describeDevice(idx, depth: 1)
        }
        if !found {
            Console.writeLine(byName ? "  no matching power device (by name)"
                                     : "  no clock-gates in the device tree")
        }
    }

    private func describeDevice(_ device: Int, depth: Int) {
        guard depth < 8 else { return }
        var pad = depth * 2
        while pad > 0 { Console.putByte(UInt8(ascii: " ")); pad -= 1 }
        Console.write(name(device))
        var gap = 18 - name(device).count
        while gap > 0 { Console.putByte(UInt8(ascii: " ")); gap -= 1 }
        if isVirtual(device) {
            Console.writeLine("virtual, follows its parents")
        } else if let addr = address(ofDevice: device), let v = status(ofDevice: device) {
            Console.write("ps "); Console.writeHex(addr, digits: 10)
            Console.write(" = "); Console.writeHex(UInt64(v), digits: 8)
            Console.write("  state "); Console.writeHex(UInt64((v >> 4) & 0xf), digits: 1)
            if v & Self.parentOff != 0 { Console.writeLine("  parent off") }
            else { Console.writeLine((v >> 4) & 0xf == Self.active ? "  on" : "  off") }
        } else {
            Console.writeLine("(no register)")
        }
        let (a, b) = parents(device)
        for pid in [a, b] where pid != 0 {
            if let pi = index(ofID: pid) { describeDevice(pi, depth: depth + 1) }
        }
    }
}

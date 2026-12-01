// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Starting one secondary CPU core to read its MIDR_EL1. This is the only way to
// learn the M6's E and M cluster part numbers: the boot core is a
// P/everest core (part 0x073), and macOS userspace cannot read MIDR at all
// (EL0 mrs SIGILLs; the hypervisor virtualises it).
//
// The mechanism is m1n1's (src/smp.c): point the target core's RVBAR at our
// reset stub (`Assembly/entry.S: _smp_reset_stub`), then poke two CPUSTART
// registers. The stub runs with the MMU off, reads MIDR into a shared slot and
// parks; the boot core polls the slot. It is a monitor command, never automatic:
// the CPUSTART offset is a guess for a SoC neither m1n1 nor xnu knows, and a
// wrong write hangs — the `wdt` net turns that into a reboot.

import _Volatile

@_extern(c, "smp_reset_stub_addr") func smp_reset_stub_addr() -> UInt64
@_extern(c, "smp_midr_slot_addr") func smp_midr_slot_addr() -> UInt64

enum SMP {
    /// m1n1: a cpu node's `reg` packs the affinity — core[7:0], cluster[10:8],
    /// die[14:11].
    static func coreOf(_ r: UInt32) -> Int { Int(r & 0xff) }
    static func clusterOf(_ r: UInt32) -> Int { Int((r >> 8) & 0x7) }
    static func dieOf(_ r: UInt32) -> Int { Int((r >> 11) & 0xf) }
    /// Between dies the whole pmgr window repeats (m1n1 `PMGR_DIE_OFFSET`).
    static let dieStride: UInt64 = 0x20_0000_0000
    /// m1n1's `CPU_START_OFF` for the t8112/t8122/t8132/t8142 family; t8152 is
    /// not in m1n1, so this is the first candidate to try (the `smp` command
    /// lets the whole base be overridden to hunt it live).
    static let defaultStartOffset: UInt64 = 0x34000

    struct Target {
        let node: ADT.Node
        let reg: UInt32
        let rvbarMMIO: UInt64        // cpu-impl-reg[0]
        let running: Bool
        var core: Int { SMP.coreOf(reg) }
        var cluster: Int { SMP.clusterOf(reg) }
        var die: Int { SMP.dieOf(reg) }
    }

    private static func isRunning(_ p: ADTProperty?) -> Bool {
        guard let s = p?.string, s.count == 7 else { return false }
        let want: [UInt8] = [0x72, 0x75, 0x6e, 0x6e, 0x69, 0x6e, 0x67]   // "running"
        for i in 0..<7 where s[i] != want[i] { return false }
        return true
    }

    /// Walk `/cpus`, handing each cpu its index and details; stop on false.
    static func forEach(_ adt: ADT, _ body: (Int, Target) -> Bool) {
        guard let cpus = adt.node(atPath: "cpus") else { return }
        var i = 0
        adt.forEachChild(cpus) { node in
            guard let reg = adt.property(node, "reg")?.u32 else { return true }
            let rvbar = adt.property(node, "cpu-impl-reg")?.u64(at: 0) ?? 0
            let t = Target(node: node, reg: reg, rvbarMMIO: rvbar,
                           running: isRunning(adt.property(node, "state")))
            let cont = body(i, t)
            i += 1
            return cont
        }
    }

    /// The CPUSTART window base to try by default: the pmgr-child `reg[0]`
    /// (0x300700000 on the M6) plus the family offset. m1n1 uses /arm-io/pmgr
    /// reg[0]; on t8152 the reg windows moved to pmgr-child.
    static func defaultStartBase(_ adt: ADT, armIO: ADT.Node) -> UInt64? {
        let node = adt.node(atPath: "arm-io/pmgr-child") ?? adt.node(atPath: "arm-io/pmgr")
        guard let node, let (r, _) = adt.reg(node, index: 0) else { return nil }
        return adt.resolve(r, through: armIO) &+ defaultStartOffset
    }

    /// Release core `index` and return the MIDR_EL1 it reports, or nil on
    /// timeout / a core that is already running / has no RVBAR register.
    static func startAndReadMIDR(_ adt: ADT, index: Int, cpuStartBase: UInt64) -> UInt64? {
        var target: Target? = nil
        forEach(adt) { i, t in if i == index { target = t; return false }; return true }
        guard let t = target, !t.running, t.rvbarMMIO != 0 else { return nil }

        let slot = smp_midr_slot_addr()
        let stub = smp_reset_stub_addr()
        let slotReg = VolatileMappedRegister<UInt64>(unsafeBitPattern: UInt(slot))
        slotReg.store(0)
        cpu_dc_civac(slot)
        CPU.dsb()

        // RVBAR: the entry point goes into the core's impl register (m1n1
        // `smp_start_cpu`); this also clears RVBAR_LOCK when sysregs are unlocked.
        VolatileMappedRegister<UInt64>(unsafeBitPattern: UInt(t.rvbarMMIO)).store(stub)
        CPU.dsb()

        let base = cpuStartBase &+ UInt64(t.die) &* dieStride
        // system-level enable, then the release bit for this core.
        VolatileMappedRegister<UInt32>(unsafeBitPattern: UInt(base &+ 0x4))
            .store(1 << UInt32(4 * t.cluster + t.core))
        VolatileMappedRegister<UInt32>(unsafeBitPattern: UInt(base &+ 0x8 &+ UInt64(4 * t.cluster)))
            .store(1 << UInt32(t.core))
        CPU.dsb()
        CPU.sev()

        let deadline = Timer.now &+ Timer.ticks(milliseconds: 500)
        while Timer.now < deadline {
            cpu_dc_civac(slot)
            let v = slotReg.load()
            if v != 0 { return v }
        }
        return nil
    }
}

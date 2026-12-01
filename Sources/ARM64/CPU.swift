// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// CPU primitives: barriers, hints, cache/TLB maintenance. Bodies in
// Assembly/cpu.S; bound here with the C calling convention.

@_extern(c, "cpu_wfe") func cpu_wfe()
@_extern(c, "cpu_wfi") func cpu_wfi()
@_extern(c, "cpu_sev") func cpu_sev()
@_extern(c, "cpu_isb") func cpu_isb()
@_extern(c, "cpu_dsb_sy") func cpu_dsb_sy()
@_extern(c, "cpu_dsb_ish") func cpu_dsb_ish()
@_extern(c, "cpu_dmb_sy") func cpu_dmb_sy()
@_extern(c, "cpu_dmb_ish") func cpu_dmb_ish()
@_extern(c, "cpu_tlbi_alle2") func cpu_tlbi_alle2()
@_extern(c, "cpu_tlbi_vmalle1") func cpu_tlbi_vmalle1()
@_extern(c, "cpu_tlbi_vmalls12e1is") func cpu_tlbi_vmalls12e1is()
@_extern(c, "cpu_tlbi_alle1is") func cpu_tlbi_alle1is()
@_extern(c, "cpu_dc_cvac") func cpu_dc_cvac(_ addr: UInt64)
@_extern(c, "cpu_dc_civac") func cpu_dc_civac(_ addr: UInt64)
@_extern(c, "cpu_ic_ivau") func cpu_ic_ivau(_ addr: UInt64)
@_extern(c, "cpu_ic_iallu") func cpu_ic_iallu()
@_extern(c, "cpu_brk") func cpu_brk()
@_extern(c, "cpu_halt") func cpu_halt()

enum ExceptionLevel: UInt64 {
    case el0 = 0, el1 = 1, el2 = 2, el3 = 3
}

enum CPU {
    @inline(__always) static func wfe() { cpu_wfe() }
    @inline(__always) static func wfi() { cpu_wfi() }
    @inline(__always) static func sev() { cpu_sev() }
    @inline(__always) static func isb() { cpu_isb() }
    @inline(__always) static func dsb() { cpu_dsb_sy() }
    @inline(__always) static func dsbISH() { cpu_dsb_ish() }
    @inline(__always) static func dmb() { cpu_dmb_sy() }
    @inline(__always) static func dmbISH() { cpu_dmb_ish() }

    /// Software breakpoint. With vectors installed the handler prints a dump
    /// and resumes after the instruction.
    @inline(__always) static func brk() { cpu_brk() }

    static func halt() -> Never { cpu_halt(); while true { cpu_wfe() } }

    static var currentEL: ExceptionLevel {
        ExceptionLevel(rawValue: (sysreg_read_currentel() >> 2) & 0x3) ?? .el0
    }
    static var midr: UInt64 { SysReg.midr }
    static var mpidr: UInt64 { SysReg.mpidr }

    enum Cache {
        static func cleanToPoC(_ addr: UInt64) { cpu_dc_cvac(addr) }
        static func cleanInvalidate(_ addr: UInt64) { cpu_dc_civac(addr) }
        static func invalidateICache(_ addr: UInt64) { cpu_ic_ivau(addr) }
        static func invalidateAllICache() { cpu_ic_iallu() }
    }
    enum TLB {
        static func invalidateAllEL2() { cpu_dsb_ish(); cpu_tlbi_alle2(); cpu_dsb_ish(); cpu_isb() }
        static func invalidateAllEL1() { cpu_dsb_ish(); cpu_tlbi_vmalle1(); cpu_dsb_ish(); cpu_isb() }
        /// Stage-1 entries of the EL we run at.
        static func invalidateCurrentEL() { CPU.currentEL == .el2 ? invalidateAllEL2() : invalidateAllEL1() }
        /// Stage 1 + 2 entries of the current VMID.
        static func invalidateStage12() { cpu_dsb_ish(); cpu_tlbi_vmalls12e1is(); cpu_dsb_ish(); cpu_isb() }
        /// All EL1&0 entries, every VMID.
        static func invalidateAllGuests() { cpu_dsb_ish(); cpu_tlbi_alle1is(); cpu_dsb_ish(); cpu_isb() }
    }
}

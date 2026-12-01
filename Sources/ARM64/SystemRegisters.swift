// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// System register access. Bodies are in Assembly/cpu.S (one leaf function
// per mrs/msr) because Embedded Swift has no inline assembly.

@_extern(c, "sysreg_read_sctlr_el1")  func sysreg_read_sctlr_el1() -> UInt64
@_extern(c, "sysreg_write_sctlr_el1") func sysreg_write_sctlr_el1(_ v: UInt64)
@_extern(c, "sysreg_read_sctlr_el2")  func sysreg_read_sctlr_el2() -> UInt64
@_extern(c, "sysreg_write_sctlr_el2") func sysreg_write_sctlr_el2(_ v: UInt64)
@_extern(c, "sysreg_read_hcr_el2")    func sysreg_read_hcr_el2() -> UInt64
@_extern(c, "sysreg_write_hcr_el2")   func sysreg_write_hcr_el2(_ v: UInt64)
@_extern(c, "sysreg_read_vbar_el1")   func sysreg_read_vbar_el1() -> UInt64
@_extern(c, "sysreg_write_vbar_el1")  func sysreg_write_vbar_el1(_ v: UInt64)
@_extern(c, "sysreg_read_vbar_el2")   func sysreg_read_vbar_el2() -> UInt64
@_extern(c, "sysreg_write_vbar_el2")  func sysreg_write_vbar_el2(_ v: UInt64)
@_extern(c, "sysreg_read_esr_el1")    func sysreg_read_esr_el1() -> UInt64
@_extern(c, "sysreg_read_esr_el2")    func sysreg_read_esr_el2() -> UInt64
@_extern(c, "sysreg_read_far_el1")    func sysreg_read_far_el1() -> UInt64
@_extern(c, "sysreg_read_far_el2")    func sysreg_read_far_el2() -> UInt64
@_extern(c, "sysreg_read_elr_el1")    func sysreg_read_elr_el1() -> UInt64
@_extern(c, "sysreg_write_elr_el1")   func sysreg_write_elr_el1(_ v: UInt64)
@_extern(c, "sysreg_read_elr_el2")    func sysreg_read_elr_el2() -> UInt64
@_extern(c, "sysreg_write_elr_el2")   func sysreg_write_elr_el2(_ v: UInt64)
@_extern(c, "sysreg_read_spsr_el1")   func sysreg_read_spsr_el1() -> UInt64
@_extern(c, "sysreg_write_spsr_el1")  func sysreg_write_spsr_el1(_ v: UInt64)
@_extern(c, "sysreg_read_spsr_el2")   func sysreg_read_spsr_el2() -> UInt64
@_extern(c, "sysreg_write_spsr_el2")  func sysreg_write_spsr_el2(_ v: UInt64)
@_extern(c, "sysreg_read_tcr_el1")    func sysreg_read_tcr_el1() -> UInt64
@_extern(c, "sysreg_write_tcr_el1")   func sysreg_write_tcr_el1(_ v: UInt64)
@_extern(c, "sysreg_read_tcr_el2")    func sysreg_read_tcr_el2() -> UInt64
@_extern(c, "sysreg_write_tcr_el2")   func sysreg_write_tcr_el2(_ v: UInt64)
@_extern(c, "sysreg_read_ttbr0_el1")  func sysreg_read_ttbr0_el1() -> UInt64
@_extern(c, "sysreg_write_ttbr0_el1") func sysreg_write_ttbr0_el1(_ v: UInt64)
@_extern(c, "sysreg_read_ttbr1_el1")  func sysreg_read_ttbr1_el1() -> UInt64
@_extern(c, "sysreg_write_ttbr1_el1") func sysreg_write_ttbr1_el1(_ v: UInt64)
@_extern(c, "sysreg_read_ttbr0_el2")  func sysreg_read_ttbr0_el2() -> UInt64
@_extern(c, "sysreg_write_ttbr0_el2") func sysreg_write_ttbr0_el2(_ v: UInt64)
@_extern(c, "sysreg_read_ttbr1_el2")  func sysreg_read_ttbr1_el2() -> UInt64
@_extern(c, "sysreg_write_ttbr1_el2") func sysreg_write_ttbr1_el2(_ v: UInt64)
@_extern(c, "sysreg_read_mair_el1")   func sysreg_read_mair_el1() -> UInt64
@_extern(c, "sysreg_write_mair_el1")  func sysreg_write_mair_el1(_ v: UInt64)
@_extern(c, "sysreg_read_mair_el2")   func sysreg_read_mair_el2() -> UInt64
@_extern(c, "sysreg_write_mair_el2")  func sysreg_write_mair_el2(_ v: UInt64)
@_extern(c, "sysreg_read_vtcr_el2")   func sysreg_read_vtcr_el2() -> UInt64
@_extern(c, "sysreg_write_vtcr_el2")  func sysreg_write_vtcr_el2(_ v: UInt64)
@_extern(c, "sysreg_read_vttbr_el2")  func sysreg_read_vttbr_el2() -> UInt64
@_extern(c, "sysreg_write_vttbr_el2") func sysreg_write_vttbr_el2(_ v: UInt64)
@_extern(c, "sysreg_read_cpacr_el1")  func sysreg_read_cpacr_el1() -> UInt64
@_extern(c, "sysreg_write_cpacr_el1") func sysreg_write_cpacr_el1(_ v: UInt64)
@_extern(c, "sysreg_read_cptr_el2")   func sysreg_read_cptr_el2() -> UInt64
@_extern(c, "sysreg_write_cptr_el2")  func sysreg_write_cptr_el2(_ v: UInt64)
@_extern(c, "sysreg_read_cntfrq_el0") func sysreg_read_cntfrq_el0() -> UInt64
@_extern(c, "sysreg_read_daif")       func sysreg_read_daif() -> UInt64
@_extern(c, "sysreg_write_daif")      func sysreg_write_daif(_ v: UInt64)
@_extern(c, "sysreg_read_currentel")  func sysreg_read_currentel() -> UInt64
@_extern(c, "sysreg_read_midr_el1")   func sysreg_read_midr_el1() -> UInt64
@_extern(c, "sysreg_read_mpidr_el1")  func sysreg_read_mpidr_el1() -> UInt64
@_extern(c, "sysreg_read_id_aa64mmfr0_el1") func sysreg_read_id_aa64mmfr0_el1() -> UInt64
@_extern(c, "sysreg_read_id_aa64mmfr1_el1") func sysreg_read_id_aa64mmfr1_el1() -> UInt64
@_extern(c, "sysreg_read_id_aa64pfr0_el1")  func sysreg_read_id_aa64pfr0_el1() -> UInt64
@_extern(c, "sysreg_read_cntpct_el0") func sysreg_read_cntpct_el0() -> UInt64
@_extern(c, "sysreg_read_cntp_ctl_el0")    func sysreg_read_cntp_ctl_el0() -> UInt64
@_extern(c, "sysreg_write_cntp_ctl_el0")   func sysreg_write_cntp_ctl_el0(_ v: UInt64)
@_extern(c, "sysreg_write_cntp_tval_el0")  func sysreg_write_cntp_tval_el0(_ v: UInt64)
@_extern(c, "sysreg_read_cnthp_ctl_el2")   func sysreg_read_cnthp_ctl_el2() -> UInt64
@_extern(c, "sysreg_write_cnthp_ctl_el2")  func sysreg_write_cnthp_ctl_el2(_ v: UInt64)
@_extern(c, "sysreg_write_cnthp_tval_el2") func sysreg_write_cnthp_tval_el2(_ v: UInt64)
@_extern(c, "sysreg_read_icc_sre_el1")     func sysreg_read_icc_sre_el1() -> UInt64
@_extern(c, "sysreg_write_icc_sre_el1")    func sysreg_write_icc_sre_el1(_ v: UInt64)
@_extern(c, "sysreg_read_icc_sre_el2")     func sysreg_read_icc_sre_el2() -> UInt64
@_extern(c, "sysreg_write_icc_sre_el2")    func sysreg_write_icc_sre_el2(_ v: UInt64)
@_extern(c, "sysreg_write_icc_pmr_el1")    func sysreg_write_icc_pmr_el1(_ v: UInt64)
@_extern(c, "sysreg_write_icc_igrpen1_el1") func sysreg_write_icc_igrpen1_el1(_ v: UInt64)
@_extern(c, "sysreg_read_icc_iar1_el1")    func sysreg_read_icc_iar1_el1() -> UInt64
@_extern(c, "sysreg_write_icc_eoir1_el1")  func sysreg_write_icc_eoir1_el1(_ v: UInt64)
@_extern(c, "cpu_irq_enable")              func cpu_irq_enable()
@_extern(c, "cpu_irq_disable")             func cpu_irq_disable()
@_extern(c, "cpu_read_sp")            func cpu_read_sp() -> UInt64

/// Typed, named access. Setters do not ISB; callers sequence barriers.
// _EL12 accessors: the guest's real EL1 state, reached from EL2 under E2H=1.
@_extern(c, "sysreg_read_sctlr_el12")  func sysreg_read_sctlr_el12() -> UInt64
@_extern(c, "sysreg_write_sctlr_el12") func sysreg_write_sctlr_el12(_ v: UInt64)
@_extern(c, "sysreg_read_cpacr_el12")  func sysreg_read_cpacr_el12() -> UInt64
@_extern(c, "sysreg_write_cpacr_el12") func sysreg_write_cpacr_el12(_ v: UInt64)
@_extern(c, "sysreg_read_ttbr0_el12")  func sysreg_read_ttbr0_el12() -> UInt64
@_extern(c, "sysreg_write_ttbr0_el12") func sysreg_write_ttbr0_el12(_ v: UInt64)
@_extern(c, "sysreg_read_ttbr1_el12")  func sysreg_read_ttbr1_el12() -> UInt64
@_extern(c, "sysreg_write_ttbr1_el12") func sysreg_write_ttbr1_el12(_ v: UInt64)
@_extern(c, "sysreg_read_tcr_el12")    func sysreg_read_tcr_el12() -> UInt64
@_extern(c, "sysreg_write_tcr_el12")   func sysreg_write_tcr_el12(_ v: UInt64)
@_extern(c, "sysreg_read_mair_el12")   func sysreg_read_mair_el12() -> UInt64
@_extern(c, "sysreg_write_mair_el12")  func sysreg_write_mair_el12(_ v: UInt64)
@_extern(c, "sysreg_read_vbar_el12")   func sysreg_read_vbar_el12() -> UInt64
@_extern(c, "sysreg_write_vbar_el12")  func sysreg_write_vbar_el12(_ v: UInt64)

enum SysReg {
    static var currentEL: UInt64 { sysreg_read_currentel() }
    static var midr: UInt64  { sysreg_read_midr_el1() }
    static var mpidr: UInt64 { sysreg_read_mpidr_el1() }
    static var idAA64MMFR0: UInt64 { sysreg_read_id_aa64mmfr0_el1() }
    static var idAA64MMFR1: UInt64 { sysreg_read_id_aa64mmfr1_el1() }
    static var idAA64PFR0: UInt64  { sysreg_read_id_aa64pfr0_el1() }
    static var cntfrq: UInt64 { sysreg_read_cntfrq_el0() }
    static var cntpct: UInt64 { sysreg_read_cntpct_el0() }
    static var sp: UInt64 { cpu_read_sp() }

    static var daif: UInt64 {
        get { sysreg_read_daif() } set { sysreg_write_daif(newValue) }
    }
    static var sctlrEL1: UInt64 {
        get { sysreg_read_sctlr_el1() } set { sysreg_write_sctlr_el1(newValue) }
    }
    static var sctlrEL2: UInt64 {
        get { sysreg_read_sctlr_el2() } set { sysreg_write_sctlr_el2(newValue) }
    }
    static var hcrEL2: UInt64 {
        get { sysreg_read_hcr_el2() } set { sysreg_write_hcr_el2(newValue) }
    }
    static var vbarEL1: UInt64 {
        get { sysreg_read_vbar_el1() } set { sysreg_write_vbar_el1(newValue) }
    }
    static var vbarEL2: UInt64 {
        get { sysreg_read_vbar_el2() } set { sysreg_write_vbar_el2(newValue) }
    }
    static var tcrEL1: UInt64 {
        get { sysreg_read_tcr_el1() } set { sysreg_write_tcr_el1(newValue) }
    }
    static var tcrEL2: UInt64 {
        get { sysreg_read_tcr_el2() } set { sysreg_write_tcr_el2(newValue) }
    }
    static var ttbr0EL1: UInt64 {
        get { sysreg_read_ttbr0_el1() } set { sysreg_write_ttbr0_el1(newValue) }
    }
    static var ttbr1EL1: UInt64 {
        get { sysreg_read_ttbr1_el1() } set { sysreg_write_ttbr1_el1(newValue) }
    }
    static var ttbr0EL2: UInt64 {
        get { sysreg_read_ttbr0_el2() } set { sysreg_write_ttbr0_el2(newValue) }
    }
    static var ttbr1EL2: UInt64 {
        get { sysreg_read_ttbr1_el2() } set { sysreg_write_ttbr1_el2(newValue) }
    }
    static var mairEL1: UInt64 {
        get { sysreg_read_mair_el1() } set { sysreg_write_mair_el1(newValue) }
    }
    static var mairEL2: UInt64 {
        get { sysreg_read_mair_el2() } set { sysreg_write_mair_el2(newValue) }
    }
    static var vtcrEL2: UInt64 {
        get { sysreg_read_vtcr_el2() } set { sysreg_write_vtcr_el2(newValue) }
    }
    static var vttbrEL2: UInt64 {
        get { sysreg_read_vttbr_el2() } set { sysreg_write_vttbr_el2(newValue) }
    }
    static var cpacrEL1: UInt64 {
        get { sysreg_read_cpacr_el1() } set { sysreg_write_cpacr_el1(newValue) }
    }
    static var cptrEL2: UInt64 {
        get { sysreg_read_cptr_el2() } set { sysreg_write_cptr_el2(newValue) }
    }

    // _EL12: the guest EL1 state, programmed from EL2 under VHE (E2H=1).
    static var sctlrEL12: UInt64 { get { sysreg_read_sctlr_el12() } set { sysreg_write_sctlr_el12(newValue) } }
    static var cpacrEL12: UInt64 { get { sysreg_read_cpacr_el12() } set { sysreg_write_cpacr_el12(newValue) } }
    static var ttbr0EL12: UInt64 { get { sysreg_read_ttbr0_el12() } set { sysreg_write_ttbr0_el12(newValue) } }
    static var ttbr1EL12: UInt64 { get { sysreg_read_ttbr1_el12() } set { sysreg_write_ttbr1_el12(newValue) } }
    static var tcrEL12:   UInt64 { get { sysreg_read_tcr_el12() }   set { sysreg_write_tcr_el12(newValue) } }
    static var mairEL12:  UInt64 { get { sysreg_read_mair_el12() }  set { sysreg_write_mair_el12(newValue) } }
    static var vbarEL12:  UInt64 { get { sysreg_read_vbar_el12() }  set { sysreg_write_vbar_el12(newValue) } }

    // Exception-syndrome registers of the *current* EL.
    static var esr: UInt64  { CPU.currentEL == .el2 ? sysreg_read_esr_el2()  : sysreg_read_esr_el1() }
    static var far: UInt64  { CPU.currentEL == .el2 ? sysreg_read_far_el2()  : sysreg_read_far_el1() }
    static var elr: UInt64  { CPU.currentEL == .el2 ? sysreg_read_elr_el2()  : sysreg_read_elr_el1() }
    static var spsr: UInt64 { CPU.currentEL == .el2 ? sysreg_read_spsr_el2() : sysreg_read_spsr_el1() }
    static var vbar: UInt64 {
        get { CPU.currentEL == .el2 ? sysreg_read_vbar_el2() : sysreg_read_vbar_el1() }
        set { if CPU.currentEL == .el2 { sysreg_write_vbar_el2(newValue) } else { sysreg_write_vbar_el1(newValue) } }
    }
}

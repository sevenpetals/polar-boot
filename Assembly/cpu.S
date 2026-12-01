// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// CPU primitives and system-register accessors for Swift (@_extern(c)).
// Embedded Swift has no inline asm, so every mrs/msr/barrier is a tiny leaf
// function here. Naming: sysreg_read_<reg> / sysreg_write_<reg>, cpu_<op>.

    .text

    .macro FN name
    .globl \name
    .type \name, %function
\name:
    .endm

    .macro SYSREG name, reg
FN sysreg_read_\name
    mrs     x0, \reg
    ret
FN sysreg_write_\name
    msr     \reg, x0
    ret
    .endm

    .macro SYSREG_RO name, reg
FN sysreg_read_\name
    mrs     x0, \reg
    ret
    .endm

    .macro SYSREG_WO name, reg
FN sysreg_write_\name
    msr     \reg, x0
    ret
    .endm

// ---- read/write registers ----
SYSREG sctlr_el1,  sctlr_el1
SYSREG sctlr_el2,  sctlr_el2
SYSREG hcr_el2,    hcr_el2
SYSREG vbar_el1,   vbar_el1
SYSREG vbar_el2,   vbar_el2
SYSREG esr_el1,    esr_el1
SYSREG esr_el2,    esr_el2
SYSREG far_el1,    far_el1
SYSREG far_el2,    far_el2
SYSREG elr_el1,    elr_el1
SYSREG elr_el2,    elr_el2
SYSREG spsr_el1,   spsr_el1
SYSREG spsr_el2,   spsr_el2
SYSREG tcr_el1,    tcr_el1
SYSREG tcr_el2,    tcr_el2
SYSREG ttbr0_el1,  ttbr0_el1
SYSREG ttbr1_el1,  ttbr1_el1
SYSREG ttbr0_el2,  ttbr0_el2
SYSREG ttbr1_el2,  S3_4_C2_C0_1   // TTBR1_EL2 (needs VHE; assemblers without it reject the name)
SYSREG mair_el1,   mair_el1
SYSREG mair_el2,   mair_el2
SYSREG vtcr_el2,   vtcr_el2
SYSREG vttbr_el2,  vttbr_el2
SYSREG cpacr_el1,  cpacr_el1
SYSREG cptr_el2,   cptr_el2
SYSREG cnthctl_el2, cnthctl_el2

// _EL12 accessors: at EL2 with E2H=1 these reach the *guest's* real EL1 state,
// where the _EL1 names would alias our own EL2 registers. Raw encodings (op1=5)
// so assemblers without the *_EL12 mnemonics still take them.
SYSREG sctlr_el12, S3_5_C1_C0_0     // SCTLR_EL12
SYSREG cpacr_el12, S3_5_C1_C0_2     // CPACR_EL12
SYSREG ttbr0_el12, S3_5_C2_C0_0     // TTBR0_EL12
SYSREG ttbr1_el12, S3_5_C2_C0_1     // TTBR1_EL12
SYSREG tcr_el12,   S3_5_C2_C0_2     // TCR_EL12
SYSREG mair_el12,  S3_5_C10_C2_0    // MAIR_EL12
SYSREG vbar_el12,  S3_5_C12_C0_0    // VBAR_EL12
SYSREG cntfrq_el0, cntfrq_el0
SYSREG sp_el0,     sp_el0
SYSREG sp_el1,     sp_el1
SYSREG daif,       daif
SYSREG vpidr_el2,  vpidr_el2
SYSREG vmpidr_el2, vmpidr_el2

// ---- read-only ----
SYSREG_RO currentel,        currentel
SYSREG_RO midr_el1,         midr_el1
SYSREG_RO mpidr_el1,        mpidr_el1
SYSREG_RO id_aa64mmfr0_el1, id_aa64mmfr0_el1
SYSREG_RO id_aa64mmfr1_el1, id_aa64mmfr1_el1
SYSREG_RO id_aa64pfr0_el1,  id_aa64pfr0_el1
SYSREG_RO cntpct_el0,       cntpct_el0
SYSREG_RO cntvct_el0,       cntvct_el0

// ---- generic timer ----
SYSREG cntp_ctl_el0,   cntp_ctl_el0
SYSREG cntp_tval_el0,  cntp_tval_el0
SYSREG cntp_cval_el0,  cntp_cval_el0
SYSREG cnthp_ctl_el2,  cnthp_ctl_el2
SYSREG cnthp_tval_el2, cnthp_tval_el2
SYSREG cnthp_cval_el2, cnthp_cval_el2

// ---- GICv3 CPU interface (system register access) ----
SYSREG icc_sre_el1,     S3_0_C12_C12_5
SYSREG icc_sre_el2,     S3_4_C12_C9_5
SYSREG icc_pmr_el1,     S3_0_C4_C6_0
SYSREG icc_igrpen1_el1, S3_0_C12_C12_7
SYSREG icc_ctlr_el1,    S3_0_C12_C12_4
SYSREG_RO icc_iar1_el1, S3_0_C12_C12_0
SYSREG_WO icc_eoir1_el1, S3_0_C12_C12_1

FN cpu_read_sp
    mov     x0, sp
    ret

// ---- barriers / hints / maintenance ----
FN cpu_wfe
    wfe
    ret
FN cpu_wfi
    wfi
    ret
FN cpu_sev
    sev
    ret
FN cpu_isb
    isb
    ret
FN cpu_dsb_sy
    dsb     sy
    ret
FN cpu_dsb_ish
    dsb     ish
    ret
FN cpu_dmb_sy
    dmb     sy
    ret
FN cpu_dmb_ish
    dmb     ish
    ret
FN cpu_tlbi_alle2
    tlbi    alle2
    ret
FN cpu_tlbi_vmalle1
    tlbi    vmalle1
    ret
FN cpu_dc_cvac                  // (addr)
    dc      cvac, x0
    ret
FN cpu_dc_civac
    dc      civac, x0
    ret
FN cpu_ic_ivau
    ic      ivau, x0
    ret
FN cpu_ic_iallu
    ic      iallu
    ret
FN cpu_irq_enable               // unmask IRQ and FIQ
    msr     daifclr, #3
    ret
FN cpu_irq_disable
    msr     daifset, #3
    ret
FN cpu_brk                      // deliberate breakpoint; handler resumes after it
    brk     #0
    ret
FN cpu_halt
    msr     daifset, #0xf
1:  wfe
    b       1b
FN cpu_vectors_address          // -> &exception_vectors
    adrp    x0, exception_vectors
    add     x0, x0, :lo12:exception_vectors
    ret

// ---- image bounds from the linker script ----
FN cpu_image_start
    adrp    x0, __image_start
    add     x0, x0, :lo12:__image_start
    ret
FN cpu_image_end
    adrp    x0, __image_end
    add     x0, x0, :lo12:__image_end
    ret
// ---- SMP: the secondary reset stub and its MIDR slot (Assembly/entry.S) ----
FN smp_reset_stub_addr          // -> &_smp_reset_stub (RVBAR target, phys=VA)
    adrp    x0, _smp_reset_stub
    add     x0, x0, :lo12:_smp_reset_stub
    ret
FN smp_midr_slot_addr           // -> &_smp_midr_slot
    adrp    x0, _smp_midr_slot
    add     x0, x0, :lo12:_smp_midr_slot
    ret

// ---- Apple IMPL-DEF sysregs the `sysprobe` monitor command reads, each wrapped
//      in ProbedAccess so an UNDEF/trapped MRS on this SoC is reported, not fatal
//      (the mrs is the first instruction, so the handler steps to `ret`). Needed
//      to answer whether FreeBSD's CTRR and FIQ sysreg reads are safe on H18.
FN sysreg_ctrr_m4_lwr_el2       // S3_0_C11_C1_0
    mrs     x0, s3_0_c11_c1_0
    ret
FN sysreg_ctrr_m4_upr_el2       // S3_0_C11_C1_1
    mrs     x0, s3_0_c11_c1_1
    ret
FN sysreg_aic_ipi_sr_el1        // S3_5_C15_C1_1
    mrs     x0, s3_5_c15_c1_1
    ret
FN sysreg_s3_5_c15_c1_3         // VM timer FIQ control
    mrs     x0, s3_5_c15_c1_3
    ret
FN sysreg_ipi_rr_local_el1      // S3_5_C15_C0_0
    mrs     x0, s3_5_c15_c0_0
    ret
FN sysreg_ipi_rr_global_el1     // S3_5_C15_C0_1
    mrs     x0, s3_5_c15_c0_1
    ret
SYSREG cntvoff_el2, cntvoff_el2
SYSREG hstr_el2,    hstr_el2
FN cpu_function_address_el1_demo
    adrp    x0, el1_demo_entry
    add     x0, x0, :lo12:el1_demo_entry
    ret
SYSREG_RO hpfar_el2, hpfar_el2
FN cpu_tlbi_vmalls12e1is
    tlbi    vmalls12e1is
    ret
FN cpu_tlbi_alle1is
    tlbi    alle1is
    ret
FN cpu_function_address_guest_demo
    adrp    x0, guest_demo_entry
    add     x0, x0, :lo12:guest_demo_entry
    ret

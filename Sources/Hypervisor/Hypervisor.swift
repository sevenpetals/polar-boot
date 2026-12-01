// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// EL2 side: configure the EL1 world, run code there, service hypercalls.

@_extern(c, "cpu_enter_el1")  func cpu_enter_el1(_ entry: UInt64, _ arg: UInt64, _ sp: UInt64) -> UInt64
@_extern(c, "cpu_el2_resume") func cpu_el2_resume(_ value: UInt64)
@_extern(c, "cpu_hvc")        func cpu_hvc(_ a0: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64) -> UInt64
@_extern(c, "sysreg_write_sp_el1")     func sysreg_write_sp_el1(_ v: UInt64)
@_extern(c, "sysreg_write_cntvoff_el2") func sysreg_write_cntvoff_el2(_ v: UInt64)
@_extern(c, "sysreg_read_cnthctl_el2")  func sysreg_read_cnthctl_el2() -> UInt64
@_extern(c, "sysreg_write_cnthctl_el2") func sysreg_write_cnthctl_el2(_ v: UInt64)
@_extern(c, "sysreg_write_hstr_el2")    func sysreg_write_hstr_el2(_ v: UInt64)
@_extern(c, "el1_demo_entry")  func el1_demo_entry(_ arg: UInt64)
@_extern(c, "cpu_function_address_el1_demo") func cpu_function_address_el1_demo() -> UInt64

/// Hypercall numbers (x0) for HVC #0 from EL1.
enum Hypercall: UInt64 {
    case ping = 0x1          // returns 0x42
    case putByte = 0x2       // x1 = byte
    case exit = 0x10         // x1 = exit code; EL2 resumes cpu_enter_el1's caller
}

enum Hypervisor {
    static let el1StackPages: UInt64 = 4
    nonisolated(unsafe) static var hvcCount: UInt64 = 0
    nonisolated(unsafe) static var configured = false

    /// HCR_EL2 and friends: EL1 is AArch64, no stage-2 yet, timers visible.
    static func configureEL2() {
        // Keep what is already there (IMO/FMO route interrupts to us) and
        // add RW so EL1 is AArch64.
        SysReg.hcrEL2 = SysReg.hcrEL2 | (1 << 31)
        sysreg_write_hstr_el2(0)                    // no CP15 traps
        sysreg_write_cntvoff_el2(0)
        sysreg_write_cnthctl_el2(0x3)               // EL1PCTEN | EL1PCEN: EL1 may use the physical timer
        SysReg.cptrEL2 = SysReg.cptrEL2 & ~(UInt64(1) << 10)   // TFP = 0 (not that we use FP)
        CPU.isb()
        configured = true
    }

    /// Give EL1 the same identity map, its own SCTLR/TCR/MAIR, and our vectors.
    static func configureEL1() {
        guard let table = MMU.kernelTable else { return }
        if MMU.isVHE {
            // Under E2H=1 the _EL1 register *names* alias our own EL2 state, so
            // the guest's EL1 context goes through the _EL12 encodings instead.
            SysReg.mairEL12 = SysReg.mairEL2
            SysReg.tcrEL12 = MMU.tcrEL1Value
            SysReg.ttbr0EL12 = table.root.raw
            SysReg.ttbr1EL12 = 0
            SysReg.vbarEL12 = Exception.vectorBase
            SysReg.cpacrEL12 = 0
            CPU.dsb(); CPU.isb()
            CPU.TLB.invalidateAllEL1()
            SysReg.sctlrEL12 = MMU.sctlrEL1RES1 | 1 << 0 | 1 << 2 | 1 << 12   // RES1 | M | C | I
            CPU.isb()
            return
        }
        SysReg.mairEL1 = SysReg.mairEL2
        SysReg.tcrEL1 = MMU.tcrEL1Value
        SysReg.ttbr0EL1 = table.root.raw
        SysReg.ttbr1EL1 = 0
        SysReg.vbarEL1 = Exception.vectorBase
        SysReg.cpacrEL1 = 0
        CPU.dsb(); CPU.isb()
        CPU.TLB.invalidateAllEL1()
        // SCTLR_EL1: RES1 | M | C | I
        SysReg.sctlrEL1 = MMU.sctlrEL1RES1 | 1 << 0 | 1 << 2 | 1 << 12
        CPU.isb()
    }

    /// Run `entry(arg)` at EL1 on a fresh stack; returns the exit code passed
    /// to Hypercall.exit.
    static func runAtEL1(entry: UInt64, arg: UInt64) -> UInt64? {
        if !configured { configureEL2() }
        configureEL1()
        guard let stack = PageAllocator.allocate(pages: el1StackPages) else { return nil }
        let top = stack.raw + el1StackPages * PageAllocator.pageSize
        // Under VHE the host runs at EL2 with TGE=1; drop it so the eret lands in
        // a real guest EL1, and restore it when the guest exits back to us. (Both
        // survive the cpu_el2_resume longjmp: TGE is in HCR_EL2, restoreTGE in a
        // callee-saved slot, like `stack` which is freed after the same return.)
        let tge: UInt64 = 1 << 27
        let restoreTGE = MMU.isVHE && (SysReg.hcrEL2 & tge) != 0
        if restoreTGE { SysReg.hcrEL2 = SysReg.hcrEL2 & ~tge; CPU.isb() }
        let code = cpu_enter_el1(entry, arg, top)
        if restoreTGE { SysReg.hcrEL2 = SysReg.hcrEL2 | tge; CPU.isb() }
        PageAllocator.free(stack, pages: el1StackPages)
        return code
    }

    /// Called from the exception handler for EC = HVC64 taken from a lower EL.
    /// Returning resumes EL1 after the HVC with x0 = frame[0].
    static func handleHypercall(_ f: ExceptionFrame) {
        hvcCount += 1
        let x0 = f.x(0), x1 = f.x(1)
        switch Hypercall(rawValue: x0) {
        case .ping:
            Console.writeLine("EL2: hypercall ping from EL1")
            f.setX(0, 0x42)
        case .putByte:
            Console.putByte(UInt8(truncatingIfNeeded: x1))
            f.setX(0, 0)
        case .exit:
            Console.write("EL2: hypercall exit, code "); Console.writeHex(x1, digits: 4); Console.putByte(0x0a)
            cpu_el2_resume(x1)                      // does not return
        case nil:
            Console.write("EL2: unknown hypercall "); Console.writeHex(x0); Console.putByte(0x0a)
            f.setX(0, UInt64.max)
        }
    }
}

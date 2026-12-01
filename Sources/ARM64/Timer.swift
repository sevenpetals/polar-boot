// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// ARM generic timer: the EL2 physical timer (CNTHP) when we run at EL2,
// otherwise the EL0/EL1 one (CNTP). On Apple the EL2 timer is wired
// straight to FIQ; on QEMU it is a private peripheral interrupt.

enum Timer {
    static var frequency: UInt64 { SysReg.cntfrq }
    static var now: UInt64 { SysReg.cntpct }

    static func ticks(microseconds us: UInt64) -> UInt64 { frequency &* us / 1_000_000 }
    static func ticks(milliseconds ms: UInt64) -> UInt64 { frequency &* ms / 1000 }

    /// Busy-wait. Nothing here sleeps: an idle poll is cheaper than an
    /// interrupt we may not have set up yet.
    static func delay(microseconds us: UInt64) {
        let deadline = now &+ ticks(microseconds: us)
        while now < deadline {}
    }

    /// At EL2 we drive the EL2 physical timer, VHE or not: it is the one
    /// that belongs to our exception level, and with E2H and TGE set the
    /// CNTP_EL0 names redirect to it anyway.
    private static var usesEL2Timer: Bool { CPU.currentEL == .el2 }

    static var control: UInt64 {
        get { usesEL2Timer ? sysreg_read_cnthp_ctl_el2() : sysreg_read_cntp_ctl_el0() }
        set {
            if usesEL2Timer { sysreg_write_cnthp_ctl_el2(newValue) }
            else { sysreg_write_cntp_ctl_el0(newValue) }
        }
    }

    static let enableBit: UInt64 = 1 << 0
    static let maskBit: UInt64 = 1 << 1
    static let statusBit: UInt64 = 1 << 2      // ISTATUS: the condition is met

    /// Fire this many ticks from now.
    static func arm(after ticks: UInt64) {
        let tval = ticks > 0x7fff_ffff ? 0x7fff_ffff : ticks
        if usesEL2Timer { sysreg_write_cnthp_tval_el2(tval) } else { sysreg_write_cntp_tval_el0(tval) }
        control = enableBit
    }

    static func stop() { control = 0 }
    static var isPending: Bool { control & (enableBit | statusBit) == (enableBit | statusBit) }

    /// Interrupt identity of the timer we drive, for controllers that need
    /// one (GICv3 PPIs; Apple wires the timer straight to FIQ).
    static var interruptID: UInt32 { usesEL2Timer ? 26 : 30 }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Minimal GICv3: enough to take a private peripheral interrupt on QEMU's
// `virt`. Distributor and redistributor come from the flattened device
// tree; the CPU interface is all system registers.

import _Volatile

struct GICv3 {
    let distributor: UInt
    let redistributor: UInt

    private var sgiBase: UInt { redistributor + 0x1_0000 }
    private func dist(_ off: UInt) -> VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: distributor + off) }
    private func rd(_ off: UInt) -> VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: redistributor + off) }
    private func sgi(_ off: UInt) -> VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: sgiBase + off) }

    /// Find `/intc` with a GICv3 binding: reg[0] distributor, reg[1] redistributors.
    static func discover(_ fdt: FDT) -> GICv3? {
        guard let intc = fdt.node(atPath: "/intc") ?? fdt.node(atPath: "/interrupt-controller"),
              let compat = fdt.property(intc, "compatible"), compat.containsString("arm,gic-v3"),
              let (d, _) = fdt.reg(intc, parent: fdt.root, index: 0),
              let (r, _) = fdt.reg(intc, parent: fdt.root, index: 1) else { return nil }
        return GICv3(distributor: UInt(d), redistributor: UInt(r))
    }

    func initialize() {
        // Distributor: affinity routing plus group 1.
        dist(0x000).store(dist(0x000).load() | (1 << 4) | (1 << 1))

        // Redistributor: wake this core up.
        let waker = rd(0x014)
        waker.store(waker.load() & ~UInt32(1 << 1))            // clear ProcessorSleep
        while waker.load() & (1 << 2) != 0 {}                  // wait for ChildrenAsleep

        // CPU interface through system registers.
        if CPU.currentEL == .el2 {
            sysreg_write_icc_sre_el2(sysreg_read_icc_sre_el2() | 0b1001)   // SRE | Enable
            CPU.isb()
        }
        sysreg_write_icc_sre_el1(sysreg_read_icc_sre_el1() | 1)
        CPU.isb()
        sysreg_write_icc_pmr_el1(0xff)                          // accept every priority
        sysreg_write_icc_igrpen1_el1(1)
        CPU.isb()
    }

    /// Enable a private interrupt (INTID < 32) as group 1.
    func enable(_ intid: UInt32) {
        precondition(intid < 32, "only PPIs and SGIs are wired up")
        sgi(0x080).store(sgi(0x080).load() | (1 << intid))      // IGROUPR0: group 1
        let prio = sgi(0x400 + UInt(intid & ~3))                // IPRIORITYR, one byte each
        let shift = UInt32(intid & 3) * 8
        prio.store((prio.load() & ~(0xff << shift)) | (0xa0 << shift))
        sgi(0x100).store(1 << intid)                            // ISENABLER0
    }

    func disable(_ intid: UInt32) { sgi(0x180).store(1 << intid) }   // ICENABLER0

    /// Acknowledge the pending interrupt; 1023 means spurious.
    func acknowledge() -> UInt32 { UInt32(truncatingIfNeeded: sysreg_read_icc_iar1_el1()) }
    func endOfInterrupt(_ intid: UInt32) { sysreg_write_icc_eoir1_el1(UInt64(intid)) }
}

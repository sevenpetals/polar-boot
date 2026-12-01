// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Apple Interrupt Controller. Device interrupts arrive as IRQ; reading the
// event register both acknowledges the interrupt and masks it, so a handler
// has to unmask when it is done. The timer never comes through here: it is
// wired straight to FIQ on every Apple core.
//
// Three versions. v1 is t8103's fixed register map; v2 (t8120 among others)
// is sized from its capability registers and its event register lives
// wherever iBoot says; v3 (t8142) is v2 with the capability registers and the
// banks wherever the tree says too. All three maps are in `AICLayout.swift`.

import _Volatile

struct AIC {
    let base: UInt
    let version: AICVersion
    let interruptCount: UInt32
    let dieCount: UInt32
    /// v2 only: the bank layout, from MAXNUMIRQ.
    let layout: AIC2Layout
    /// Where the event register is. v1: fixed. v2/v3: the tree's
    /// `aic-iack-offset`, or nil when the tree did not carry it — then nothing
    /// can be acknowledged and no interrupt may be enabled.
    let eventOffset: UInt?
    /// The controller-wide config register: 0x014 on v2, the tree's
    /// `aicglbcfg-offset` on v3.
    let configOffset: UInt

    private func reg(_ off: UInt) -> VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + off) }

    static func discover(_ adt: ADT, armIO: ADT.Node) -> AIC? {
        guard let node = adt.node(atPath: "arm-io/aic"),
              let compat = adt.property(node, "compatible"),
              let (regBase, _) = adt.reg(node) else { return nil }
        let base = UInt(adt.resolve(regBase, through: armIO))
        if compat.containsString("aic,1") {
            let info = VolatileMappedRegister<UInt32>(unsafeBitPattern: base + AIC1Layout.info).load()
            return AIC(base: base, version: .v1, interruptCount: info & 0xffff, dieCount: 1,
                       layout: AIC2Layout(maxIRQ: 0), eventOffset: AIC1Layout.event,
                       configOffset: AIC2Layout.config)
        }
        let version: AICVersion
        if compat.containsString("aic,2") { version = .v2 }
        else if compat.containsString("aic,3") { version = .v3 }
        else { return nil }
        func offset(_ name: StaticString, _ fixed: UInt) -> UInt? {
            // v2 has these at fixed offsets; v3 carries each one in the tree
            // and m1n1 treats a missing one as fatal there, so do the same.
            if let v = adt.property(node, name)?.u32 { return UInt(v) }
            return version == .v2 ? fixed : nil
        }
        guard let cap0Offset = offset("cap0-offset", AIC2Layout.cap0),
              let maxnumOffset = offset("maxnumirq-offset", AIC2Layout.maxnumirq),
              let configBase = offset("extint-baseaddress", AIC2Layout.irqConfig),
              let config = offset("aicglbcfg-offset", AIC2Layout.config) else { return nil }
        let cap0 = VolatileMappedRegister<UInt32>(unsafeBitPattern: base + cap0Offset).load()
        let maxnum = VolatileMappedRegister<UInt32>(unsafeBitPattern: base + maxnumOffset).load()
        let maxIRQ = AIC2Layout.maxIRQ(maxnumirq: maxnum)
        guard maxIRQ > 0, maxIRQ <= 0x80 * 32 else { return nil }
        // m1n1 keeps three strides (IRQ_CFG, the set banks, the clear banks)
        // and falls back to the derived one for each; every t8142 tree writes
        // the same value into all three, and one stride is what the layout has.
        let stride = adt.property(node, "intmaskset-stride")?.u32.map { UInt($0) }
        let event = adt.property(node, "aic-iack-offset")?.u32.map { UInt($0) }
        return AIC(base: base, version: version,
                   interruptCount: AIC2Layout.interruptCount(cap0: cap0) * AIC2Layout.dieCount(cap0: cap0),
                   dieCount: AIC2Layout.dieCount(cap0: cap0),
                   layout: AIC2Layout(maxIRQ: maxIRQ, configBase: configBase, dieStride: stride),
                   eventOffset: event, configOffset: config)
    }

    /// Can an interrupt be taken and acknowledged? Without the event register
    /// an enabled interrupt would be taken forever, so nothing is enabled.
    var canAcknowledge: Bool { eventOffset != nil }

    /// v2/v3: the controller as a whole has an enable bit; iBoot normally
    /// leaves it set. Setting it again is harmless.
    func enableController() {
        guard version.isSized else { return }
        let r = reg(configOffset)
        if r.load() & AIC2Layout.configEnable == 0 { r.store(r.load() | AIC2Layout.configEnable) }
    }

    private func setBit(_ bank1: UInt, _ bank2: UInt, _ irq: UInt32) {
        let (off, bit) = version == .v1 ? AIC1Layout.bitmap(bank1, irq) : layout.bitmap(bank2, irq)
        reg(off).store(bit)
    }

    /// Route `irq` to this core and unmask it. v1 has a target register per
    /// interrupt; v2 and v3 leave routing to the firmware's IRQ_CFG, as m1n1
    /// and Linux do.
    func enable(_ irq: UInt32) {
        guard canAcknowledge else { return }
        if version == .v1 { reg(AIC1Layout.targetCPU + UInt(irq) * 4).store(1) }
        setBit(AIC1Layout.maskClear, layout.maskClear, irq)
    }

    func disable(_ irq: UInt32) { setBit(AIC1Layout.maskSet, layout.maskSet, irq) }

    /// Reading acknowledges and masks whatever was pending.
    func nextEvent() -> AICEvent {
        guard let off = eventOffset else { return AICEvent(raw: 0, version: version) }
        return AICEvent(raw: reg(off).load(), version: version)
    }

    /// Raise an interrupt in software, which is how we can prove delivery
    /// without depending on a device being configured correctly.
    func trigger(_ irq: UInt32) { setBit(AIC1Layout.softwareSet, layout.softwareSet, irq) }
    func clearSoftware(_ irq: UInt32) { setBit(AIC1Layout.softwareClear, layout.softwareClear, irq) }

    /// Let it fire again after the handler has dealt with the source.
    func unmask(_ irq: UInt32) { setBit(AIC1Layout.maskClear, layout.maskClear, irq) }

    func describe() {
        Console.write("  AIC "); Console.write(version.name)
        Console.write(" at "); Console.writeHex(UInt64(base))
        Console.write(", "); Console.writeDecimal(UInt64(interruptCount)); Console.write(" interrupts")
        if version.isSized {
            Console.write(", "); Console.writeDecimal(UInt64(dieCount)); Console.write(dieCount == 1 ? " die" : " dies")
            Console.write(", banks for "); Console.writeDecimal(UInt64(layout.maxIRQ))
            Console.write(" from +"); Console.writeHex(UInt64(layout.configBase), digits: 4)
            Console.write(" (mask clr +"); Console.writeHex(UInt64(layout.maskClear), digits: 4)
            Console.write(", die stride +"); Console.writeHex(UInt64(layout.dieStride), digits: 4); Console.write(")")
            if let e = eventOffset {
                Console.write(", event +"); Console.writeHex(UInt64(e), digits: 4)
            } else {
                Console.write(", event register unknown (no aic-iack-offset): nothing enabled")
            }
        }
        Console.putByte(0x0a)
    }
}

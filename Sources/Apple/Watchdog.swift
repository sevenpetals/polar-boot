// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Apple watchdog timer. Its only job here is the reset the debug cable on
// this desk cannot do: writing a zero count with a short alarm and arming
// the timer resets the SoC a moment later.
//
// Registers (m1n1's src/wdt.c): COUNT 0x10, ALARM 0x14, CTL 0x1c, at the
// base in the ADT's /arm-io/wdt `reg`, which is relative to arm-io.
//
// A tree with `wdt-version` 2 or 3 (the J313 is 2, the J813 is 3) also
// names a **secondary** watchdog: `reg[2]`, a single word, which m1n1's
// `wdt_disable` writes zero to right after the primary's CTL. Disabling only
// the primary is what this did before, and the J313 never complained; the
// secondary is taken along now because m1n1 always did and t8142 is
// unverified.

import _Volatile

struct Watchdog {
    let base: UInt
    /// The secondary watchdog's one register, on trees that have one.
    let secondary: UInt?

    private var count: VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x10) }
    private var alarm: VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x14) }
    private var control: VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x1c) }

    init(base: UInt, secondary: UInt? = nil) { self.base = base; self.secondary = secondary }

    /// Find the watchdog through the Apple device tree. nil when there is
    /// none (QEMU virt, or an ADT without the node).
    static func discover(_ adt: ADT, armIO: ADT.Node) -> Watchdog? {
        guard let node = adt.node(atPath: "arm-io/wdt"), let (reg, _) = adt.reg(node) else { return nil }
        var second: UInt? = nil
        if let v = adt.property(node, "wdt-version")?.u32, v == 2 || v == 3, let (r2, _) = adt.reg(node, index: 2) {
            second = UInt(adt.resolve(r2, through: armIO))
        }
        return Watchdog(base: UInt(adt.resolve(reg, through: armIO)), secondary: second)
    }

    /// The same, through a flattened device tree — how a payload finds it.
    /// `reg` is flat in the trees a loader hands over (m1n1's kboot included).
    static func discover(_ fdt: FDT) -> Watchdog? {
        guard let (node, parent) = fdt.node(compatible: "apple,wdt"),
              let (reg, _) = fdt.reg(node, parent: parent), reg != 0 else { return nil }
        return Watchdog(base: UInt(reg))
    }

    /// Stop the watchdog from firing on its own — both of them, when the
    /// tree names two (m1n1's `wdt_disable`).
    func disable() {
        control.store(0)
        if let s = secondary { VolatileMappedRegister<UInt32>(unsafeBitPattern: s).store(0) }
    }

    /// The watchdog counts at the SoC's 24 MHz reference clock (clkref), NOT
    /// CNTFRQ. On t8103 CNTFRQ is 24 MHz so the two matched, but on t8142/t8152
    /// CNTFRQ is 1 GHz — using it armed the alarm ~41x too long. Measured on the
    /// bench M6 2026-09-26: WDT COUNT advanced 24.25 MHz against CNTPCT.
    static let tickRate: UInt32 = 24_000_000

    /// Reset the machine unless someone calls `pet()` within `seconds`.
    /// Insurance for bring-up: a wedged console then costs a reboot rather
    /// than a trip to the power button. Opt-in through the monitor's `wdt`,
    /// because emulators that describe a watchdog in their device tree do
    /// not necessarily answer at its registers.
    /// The alarm counts 24 MHz ticks in 32 bits, so it tops out near 178 s.
    /// Asking for more used to wrap and reset the machine a second later.
    static var maxSeconds: UInt32 { UInt32(UInt32.max / max(tickRate, 1)) }

    func arm(seconds: UInt32) {
        let seconds = min(seconds, Self.maxSeconds)
        alarm.store(Self.tickRate &* seconds)
        count.store(0)
        control.store(4)
    }

    func pet() { count.store(0) }

    /// Arm it to fire almost immediately. Does not return on real hardware.
    func reset() -> Never {
        alarm.store(0x10_0000)
        count.store(0)
        control.store(4)
        while true { CPU.wfe() }
    }
}

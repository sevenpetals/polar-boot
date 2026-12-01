// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Apple "s5l" UART (Samsung-derived), the debug console on Apple SoCs.
// iBoot/m1n1 leave it configured; we only move bytes.

import _Volatile

struct S5LUART: ConsoleBackend {
    let base: UInt

    private var utrstat: VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x10) }
    private var ufstat:  VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x18) }
    private var utxh:    VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x20) }
    private var urxh:    VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x24) }
    private var ubrdiv:  VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x28) }

    /// The reference clock behind the baud divider, m1n1's `UART_CLOCK`.
    static let clock: UInt32 = 24_000_000

    private static let rxReady: UInt32 = 1 << 0     // UTRSTAT: receive buffer has data
    private static let txEmpty: UInt32 = 1 << 1     // UTRSTAT: transmit buffer empty
    private static let txDone: UInt32  = 1 << 2     // UTRSTAT: transmitter idle

    init(base: UInt) { self.base = base }

    func setup() {}

    /// The divisor m1n1 writes for a rate: `UBRDIV = (clock/baud + 7)/16 - 1`
    /// (uart.c `uart_setbaud`). Pure, so the formula can be reasoned about
    /// without the register: 1500000 → 0, 115200 → 12 at a 24 MHz clock.
    static func divisor(baud: UInt32) -> UInt32 { (clock / baud + 7) / 16 &- 1 }

    /// Change the line rate. iBoot comes up at 115200; m1n1 and its proxyclient
    /// raise the s5l UART to 1500000, which is what the desk rig pins. A machine
    /// reached straight from iBoot (no m1n1, e.g. t8152) stays at 115200 until
    /// this runs. Drains first so the bytes already queued leave at the old
    /// rate, the way `uart_setbaud` flushes before touching UBRDIV.
    func setBaud(_ rate: UInt32) {
        guard rate > 0 else { return }
        flush()
        ubrdiv.store(Self.divisor(baud: rate))
    }

    private var ucon: VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x04) }
    private static let uconRXModeIRQ: UInt32 = 1          // UCON_RXMODE = IRQ
    private static let uconRXThreshEnable: UInt32 = 1 << 12
    private static let uconRXTimeoutEnable: UInt32 = 1 << 9
    private static let statusRXThresh: UInt32 = 1 << 4    // write to clear
    private static let statusRXTimeout: UInt32 = 1 << 9

    /// Raise an interrupt when bytes arrive (threshold or receive timeout).
    /// Turning it off leaves UCON_RXMODE alone: clearing it stops the
    /// receiver entirely, which takes the console with it.
    func enableReceiveInterrupt(_ on: Bool) {
        let enables = Self.uconRXThreshEnable | Self.uconRXTimeoutEnable
        if on {
            ucon.store(ucon.load() | Self.uconRXModeIRQ | enables)
            clearReceiveStatus()
        } else {
            ucon.store((ucon.load() & ~enables) | Self.uconRXModeIRQ)
        }
    }

    func clearReceiveStatus() { utrstat.store(Self.statusRXThresh | Self.statusRXTimeout) }

    /// UCON, UTRSTAT, UFSTAT as they stand, for the monitor.
    var registers: (UInt32, UInt32, UInt32) { (ucon.load(), utrstat.load(), ufstat.load()) }

    func putByte(_ b: UInt8) {
        while utrstat.load() & Self.txEmpty == 0 {}
        utxh.store(UInt32(b))
    }

    func getByte() -> UInt8? {
        // non-FIFO mode reports via UTRSTAT.RXD, FIFO mode via UFSTAT's count
        if utrstat.load() & Self.rxReady == 0 && ufstat.load() & 0xf == 0 { return nil }
        return UInt8(truncatingIfNeeded: urxh.load())
    }

    func flush() {
        while utrstat.load() & Self.txDone == 0 {}
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// ARM PL011 UART — the console on QEMU `virt` (base 0x0900_0000).
// Apple s5l UART gets its own backend when we move to real hardware.

import _Volatile

struct PL011: ConsoleBackend {
    let base: UInt

    // Register offsets
    private var dr:   VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x00) }
    private var fr:   VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x18) }
    private var ibrd: VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x24) }
    private var fbrd: VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x28) }
    private var lcrh: VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x2c) }
    private var cr:   VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x30) }
    private var imsc: VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x38) }

    private static let frTXFF: UInt32 = 1 << 5   // transmit FIFO full
    private static let frBUSY: UInt32 = 1 << 3
    private static let frRXFE: UInt32 = 1 << 4   // receive FIFO empty

    init(base: UInt) { self.base = base }

    func setup() {
        cr.store(0)                 // disable while configuring
        imsc.store(0)               // mask interrupts
        ibrd.store(13)              // 24 MHz / (16 * 115200) ≈ 13.02
        fbrd.store(1)
        lcrh.store(0x70)            // 8N1, FIFO enable
        cr.store(0x301)             // UARTEN | TXE | RXE
    }

    func putByte(_ b: UInt8) {
        while fr.load() & Self.frTXFF != 0 {}
        dr.store(UInt32(b))
    }

    /// Non-blocking read; nil when the receive FIFO is empty.
    func getByte() -> UInt8? {
        if fr.load() & Self.frRXFE != 0 { return nil }
        return UInt8(truncatingIfNeeded: dr.load())
    }

    func flush() {
        while fr.load() & Self.frBUSY != 0 {}
    }
}

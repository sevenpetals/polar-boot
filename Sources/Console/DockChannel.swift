// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The UART behind Apple's debug cable on machines where the s5l UART has no
// wire to it. m1n1 calls it dockchannel and uses it as a second console; on
// some rigs it is the only one anyone can see, which is how this came up —
// an image that printed perfectly well to 0x235200000 was silent, because
// nothing on that desk was listening to 0x235200000.
//
// No clock, no baud divisor, no interrupt. Wait for room, write a byte; ask
// how many bytes are waiting, take one. m1n1's src/dockchannel_uart.c is the
// reference and these four offsets are the whole interface.

import _Volatile

struct DockChannelUART: ConsoleBackend {
    let base: UInt

    private var transmit: VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x4004) }
    private var transmitFree: VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x4014) }
    /// The byte is in bits 15:8; the low byte is how many are left.
    private var receive: VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x401c) }
    private var receiveCount: VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + 0x402c) }

    func setup() {}                       // nothing to program

    func putByte(_ b: UInt8) {
        // Bounded, so a cable that is not there cannot wedge the machine.
        var spins = 0
        while transmitFree.load() == 0 {
            spins += 1
            if spins > 1_000_000 { return }
        }
        transmit.store(UInt32(b))
    }

    func getByte() -> UInt8? {
        guard receiveCount.load() != 0 else { return nil }
        return UInt8(truncatingIfNeeded: receive.load() >> 8)
    }

    func flush() {}
}

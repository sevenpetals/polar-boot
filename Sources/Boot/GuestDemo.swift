// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Guest payload for the demo VM (monitor `vm`). Runs at EL1 behind stage 2:
// touches its RAM window, pokes the emulated MMIO window, then exits.

import _Volatile

@_extern(c, "guest_ldp") func guest_ldp(_ addr: UInt64, _ out: UnsafeMutablePointer<UInt64>)

@_cdecl("guest_demo_entry")
public func guestDemoEntry(ramIPA: UInt64) {
    Console.write("Guest: hello from EL"); Console.writeDecimal(CPU.currentEL.rawValue)
    Console.write(", RAM at IPA "); Console.writeHex(ramIPA, digits: 10); Console.putByte(0x0a)

    let ram = UnsafeMutablePointer<UInt64>(bitPattern: UInt(ramIPA))!
    ram[0] = 0x1122_3344_5566_7788
    ram[1] = ramIPA ^ 0xffff_ffff_ffff_ffff
    Console.write("Guest: RAM[0] readback "); Console.writeHex(ram[0]); Console.putByte(0x0a)

    let mmio32 = VolatileMappedRegister<UInt32>(unsafeBitPattern: 0x9000_0000)
    let v = mmio32.load()
    Console.write("Guest: MMIO read gave "); Console.writeHex(UInt64(v), digits: 8); Console.putByte(0x0a)
    let mmio64 = VolatileMappedRegister<UInt64>(unsafeBitPattern: 0x9000_0008)
    mmio64.store(0xcafe_f00d_0000_0001)
    let mmio8 = VolatileMappedRegister<UInt8>(unsafeBitPattern: 0x9000_0010)
    mmio8.store(0x5a)

    // A pair load from MMIO: ARM leaves ESR.ISS.ISV == 0 for pairs, so the
    // hypervisor must decode the instruction to trace it — exercises the
    // InstructionDecode fallback path, not the syndrome fast path.
    var pair: (UInt64, UInt64) = (0, 0)
    withUnsafeMutablePointer(to: &pair) {
        $0.withMemoryRebound(to: UInt64.self, capacity: 2) { guest_ldp(0x9000_0000, $0) }
    }
    Console.write("Guest: MMIO ldp gave "); Console.writeHex(pair.0)
    Console.write(" "); Console.writeHex(pair.1); Console.putByte(0x0a)

    Console.writeLine("Guest: done, exiting")
    _ = cpu_hvc(Hypercall.exit.rawValue, 0x77, 0, 0)
    while true { CPU.wfe() }
}

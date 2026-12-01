// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// A small AArch64 EL1 payload used by the monitor's `el1` command: proves
// the EL2->EL1 eret path, EL1 exceptions on our shared vectors, and HVC.

@_cdecl("el1_demo_entry")
public func el1DemoEntry(arg: UInt64) {
    Console.write("EL1: hello, CurrentEL = EL"); Console.writeDecimal(CPU.currentEL.rawValue)
    Console.write(", arg = "); Console.writeHex(arg, digits: 4); Console.putByte(0x0a)
    Console.write("EL1: SCTLR_EL1 = "); Console.writeHex(SysReg.sctlrEL1)
    Console.write("  SP = "); Console.writeHex(SysReg.sp); Console.putByte(0x0a)

    let r = cpu_hvc(Hypercall.ping.rawValue, 0, 0, 0)
    Console.write("EL1: ping returned "); Console.writeHex(r, digits: 2); Console.putByte(0x0a)

    // Message through the hypervisor byte by byte.
    let msg: StaticString = "EL1: via hypercall putByte\n"
    msg.withUTF8Buffer { buf in
        for b in buf { _ = cpu_hvc(Hypercall.putByte.rawValue, UInt64(b), 0, 0) }
    }

    Console.writeLine("EL1: testing BRK at EL1...")
    CPU.brk()
    Console.writeLine("EL1: BRK resumed at EL1")

    _ = cpu_hvc(Hypercall.exit.rawValue, arg &+ 1, 0, 0)
    Console.writeLine("EL1: exit hypercall returned?!")
    while true { CPU.wfe() }
}

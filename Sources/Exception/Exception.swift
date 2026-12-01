// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Exception handling: vector install, syndrome decode, register dump.
// Assembly/vectors.S saves the context to a 36-slot frame and calls
// exception_handler(frame, vector); returning resumes at frame.elr.

@_extern(c, "cpu_vectors_address") func cpu_vectors_address() -> UInt64

/// View over the frame laid out by vectors.S.
struct ExceptionFrame {
    let base: UnsafeMutablePointer<UInt64>

    func x(_ n: Int) -> UInt64 { base[n] }
    func setX(_ n: Int, _ v: UInt64) { base[n] = v }
    var sp: UInt64   { base[31] }
    var elr: UInt64  { get { base[32] } nonmutating set { base[32] = newValue } }
    var spsr: UInt64 { base[33] }
    var esr: UInt64  { base[34] }
    var far: UInt64  { base[35] }
}

/// ESR_ELx.EC values we name.
enum ExceptionClass: UInt64 {
    case unknown = 0x00, wfx = 0x01, fpSIMDAccess = 0x07, illegalState = 0x0e
    case svc64 = 0x15, hvc64 = 0x16, smc64 = 0x17, msrMrsTrap = 0x18
    case instructionAbortLower = 0x20, instructionAbortSame = 0x21, pcAlignment = 0x22
    case dataAbortLower = 0x24, dataAbortSame = 0x25, spAlignment = 0x26
    case fpException = 0x2c, serror = 0x2f
    case breakpointLower = 0x30, breakpointSame = 0x31
    case stepLower = 0x32, stepSame = 0x33
    case watchpointLower = 0x34, watchpointSame = 0x35
    case brk = 0x3c

    var name: StaticString {
        switch self {
        case .unknown: return "Unknown"
        case .wfx: return "WFI/WFE trap"
        case .fpSIMDAccess: return "FP/SIMD access"
        case .illegalState: return "Illegal execution state"
        case .svc64: return "SVC (AArch64)"
        case .hvc64: return "HVC (AArch64)"
        case .smc64: return "SMC (AArch64)"
        case .msrMrsTrap: return "MSR/MRS trap"
        case .instructionAbortLower: return "Instruction abort (lower EL)"
        case .instructionAbortSame: return "Instruction abort (same EL)"
        case .pcAlignment: return "PC alignment fault"
        case .dataAbortLower: return "Data abort (lower EL)"
        case .dataAbortSame: return "Data abort (same EL)"
        case .spAlignment: return "SP alignment fault"
        case .fpException: return "FP exception"
        case .serror: return "SError"
        case .breakpointLower: return "Breakpoint (lower EL)"
        case .breakpointSame: return "Breakpoint (same EL)"
        case .stepLower: return "Software step (lower EL)"
        case .stepSame: return "Software step (same EL)"
        case .watchpointLower: return "Watchpoint (lower EL)"
        case .watchpointSame: return "Watchpoint (same EL)"
        case .brk: return "BRK"
        }
    }
}

enum Exception {
    /// Point VBAR_ELx (current EL) at our table.
    static func install() {
        SysReg.vbar = cpu_vectors_address()
        CPU.isb()
    }

    static var vectorBase: UInt64 { SysReg.vbar }

    static func vectorName(_ v: UInt64) -> StaticString {
        switch v {
        case 0: return "sync (current EL, SP0)"
        case 1: return "irq (current EL, SP0)"
        case 2: return "fiq (current EL, SP0)"
        case 3: return "serror (current EL, SP0)"
        case 4: return "sync (current EL, SPx)"
        case 5: return "irq (current EL, SPx)"
        case 6: return "fiq (current EL, SPx)"
        case 7: return "serror (current EL, SPx)"
        case 8: return "sync (lower EL, AArch64)"
        case 9: return "irq (lower EL, AArch64)"
        case 10: return "fiq (lower EL, AArch64)"
        case 11: return "serror (lower EL, AArch64)"
        case 12: return "sync (lower EL, AArch32)"
        case 13: return "irq (lower EL, AArch32)"
        case 14: return "fiq (lower EL, AArch32)"
        case 15: return "serror (lower EL, AArch32)"
        default: return "?"
        }
    }

    static func dump(_ f: ExceptionFrame, vector: UInt64) {
        let ec = (f.esr >> 26) & 0x3f
        // The panel hears about it first — except the deliberate BRK #0 every
        // boot takes to prove the vectors work, which is not a fault.
        if !(vector == 4 && ec == ExceptionClass.brk.rawValue && f.esr & 0xffff == 0) { BootStrip.fault() }
        let iss = f.esr & 0x1ff_ffff
        Console.writeLine("")
        Console.writeLine("Exception:")
        Console.write("  vector  = "); Console.writeDecimal(vector); Console.write(" "); Console.writeLine(vectorName(vector))
        Console.write("  EL      = EL"); Console.writeDecimal(CPU.currentEL.rawValue); Console.putByte(UInt8(ascii: "\n"))
        Console.write("  ESR     = "); Console.writeHex(f.esr)
        Console.write("  EC="); Console.writeHex(ec, digits: 2)
        Console.write(" ISS="); Console.writeHex(iss, digits: 7)
        Console.write("  ")
        if let cls = ExceptionClass(rawValue: ec) { Console.writeLine(cls.name) } else { Console.writeLine("(unnamed EC)") }
        Console.write("  FAR     = "); Console.writeHex(f.far);  Console.putByte(UInt8(ascii: "\n"))
        Console.write("  ELR     = "); Console.writeHex(f.elr)
        // ELR as an image offset, so a crash maps straight to a symbol
        // (llvm-nm build/polar-boot.elf) without guessing the load base.
        let imgStart = Platform.imageStart.raw, imgEnd = Platform.imageEnd.raw
        if f.elr >= imgStart, f.elr < imgEnd {
            Console.write("  (image+"); Console.writeHex(f.elr &- imgStart, digits: 6); Console.write(")")
        }
        Console.putByte(UInt8(ascii: "\n"))
        Console.write("  SPSR    = "); Console.writeHex(f.spsr); Console.putByte(UInt8(ascii: "\n"))
        Console.write("  SP      = "); Console.writeHex(f.sp);   Console.putByte(UInt8(ascii: "\n"))
        var i = 0
        while i < 31 {
            Console.write("  x")
            Console.writeDecimal(UInt64(i))
            if i < 10 { Console.write(" ") }
            Console.write(" = "); Console.writeHex(f.x(i))
            if i + 1 < 31 {
                Console.write("   x"); Console.writeDecimal(UInt64(i + 1))
                if i + 1 < 10 { Console.write(" ") }
                Console.write(" = "); Console.writeHex(f.x(i + 1))
            }
            Console.putByte(UInt8(ascii: "\n"))
            i += 2
        }
    }
}

/// A register this machine may or may not answer at.
///
/// Apple's device tree describes hardware the machine running it need not
/// implement. qemu-sptm's darwin machine has a `wdt` node and does not have the
/// block: reading or writing the count at +0x10 raises a synchronous external
/// abort (`ISS=0x50`), and the control register at +0x1c does not fault at all,
/// it simply never completes. Real j313 silicon answers both.
///
/// Nothing distinguishes the two beforehand — the emulator even reports
/// `model = Macmini9,1` — so the harmless register is poked and the abort, if
/// it comes, is stepped over instead of halting.
///
/// **This does not make touching a power-gated block safe.** Those hang on this
/// SoC rather than aborting, and a hang has no exception to catch. It is only
/// good for "is this block here at all", asked at an address that faults
/// cleanly when it is not.
enum ProbedAccess {
    nonisolated(unsafe) static var expected = false
    nonisolated(unsafe) static var faulted = false

    /// Run `body`; false if it took a data abort.
    @inline(never)
    static func attempt(_ body: () -> Void) -> Bool {
        expected = true
        faulted = false
        body()
        CPU.dsb()                       // the abort must land before we look
        CPU.isb()
        expected = false
        return !faulted
    }
}

/// Called from vectors.S. Returning resumes execution at frame.elr.
@_cdecl("exception_handler")
public func exceptionHandler(frame: UnsafeMutablePointer<UInt64>, vector: UInt64) {
    let f = ExceptionFrame(base: frame)
    let ec = (f.esr >> 26) & 0x3f

    // A probe that was allowed to fail. Step over the access and carry on
    // without a dump: this is a question being answered, not a bug.
    // 0x25 data abort (a gated/unmapped device), or 0x00 undefined / 0x18
    // trapped MSR/MRS (a sysreg this core does not implement) — the `sysprobe`
    // command asks whether a register reads at all, so an UNDEF is an answer.
    if ProbedAccess.expected, vector == 4,
       ec == ExceptionClass.dataAbortSame.rawValue || ec == 0x00 || ec == 0x18 {
        ProbedAccess.faulted = true
        f.elr = f.elr + 4
        return
    }

    switch vector % 4 {
    case 1, 2:                                     // IRQ, FIQ at any EL
        Interrupts.handle(vector: vector)
        return
    default:
        break
    }

    if vector == 8, ec == ExceptionClass.hvc64.rawValue {
        Hypervisor.handleHypercall(f)              // HVC64 from EL1: no dump, ELR already past it
        return
    }
    if vector == 8, Hypervisor.current != nil {
        if ec == ExceptionClass.dataAbortLower.rawValue { Hypervisor.handleStage2DataAbort(f); return }
        if ec == ExceptionClass.instructionAbortLower.rawValue { Hypervisor.handleGuestInstructionAbort(f) }
    }

    Exception.dump(f, vector: vector)
    if vector == 4, ec == ExceptionClass.brk.rawValue {
        let comment = f.esr & 0xffff
        if comment == 0 {
            // Deliberate breakpoint (CPU.brk): step past it and continue.
            Console.writeLine("  -> BRK #0: resuming after instruction")
            f.elr = f.elr + 4
            return
        }
        // Embedded Swift emits BRK #1 for runtime traps (overflow, bounds,
        // force-unwrap of nil, precondition). Never resume those.
        Console.write("  -> Swift runtime trap (BRK #"); Console.writeDecimal(comment)
        Console.write(") at image offset "); Console.writeHex(f.elr &- Platform.imageStart.raw, digits: 6); Console.putByte(0x0a)
    }

    Console.writeLine("Unrecoverable exception, halting.")
    Console.flush()
    CPU.halt()
}

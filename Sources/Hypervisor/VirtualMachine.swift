// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Stage-2 world: a VirtualMachine owns a stage-2 table (IPA -> PA) and one
// VirtualCPU. Phase 4 model: the vCPU runs at EL1 on this core via
// cpu_enter_el1; traps land in the EL2 exception handler and either get
// serviced (hypercall, MMIO trace) or end the run with an exit reason.
//
// Stage-2 MMIO trace: a window is left
// UNMAPPED at stage 2 but backed by real memory (`mmioPA`). Every guest access
// faults to EL2; we decode it (ESR.ISS fast path, else InstructionDecode reads
// the faulting instruction), replay it against the backing at the real width,
// log it, and step the guest over the instruction. Today the backing is a
// scratch page so the demo round-trips in QEMU; the same handler will replay
// against real device PAs once a guest runs under VHE on hardware.

import _Volatile

@_extern(c, "sysreg_read_hpfar_el2") func sysreg_read_hpfar_el2() -> UInt64
@_extern(c, "cpu_function_address_guest_demo") func cpu_function_address_guest_demo() -> UInt64

enum VMExit: UInt64 {
    case none = 0
    case hypercallExit = 1        // guest asked to stop (code in VirtualCPU.exitCode)
    case stage2Fault = 2          // unhandled stage-2 abort
    case instructionAbort = 3
    case unknownTrap = 4
}

struct VirtualCPU {
    var entry: UInt64 = 0
    var arg: UInt64 = 0
    var stackTop: UInt64 = 0
    var exit: VMExit = .none
    var exitCode: UInt64 = 0
    var faultIPA: UInt64 = 0
    var faultESR: UInt64 = 0
    var faultELR: UInt64 = 0
    var mmioReads: UInt64 = 0
    var mmioWrites: UInt64 = 0
}

struct VirtualMachine {
    static let ipaBits: UInt64 = 40
    let vmid: UInt64
    var stage2: PageTable
    var vcpu = VirtualCPU()
    /// Guest RAM window: IPA -> backing pages we allocated.
    var guestRAMIPA: UInt64 = 0
    var guestRAMPA: PhysicalAddress = PhysicalAddress(0)
    var guestRAMSize: UInt64 = 0
    /// IPA range left unmapped at stage 2 so its accesses trap (are traced).
    var mmioIPA: UInt64 = 0
    var mmioSize: UInt64 = 0
    /// Real backing the traced window is replayed against (a scratch page in the
    /// demo; a device PA once we trace real hardware). Offset by (ipa - mmioIPA).
    var mmioPA: PhysicalAddress = PhysicalAddress(0)
    /// Print every traced access. Off keeps the trap-and-replay but stays quiet.
    var traceLog = false

    static func create(vmid: UInt64) -> VirtualMachine? {
        guard let t = PageTable.allocateRoot(startLevel: 1, stage2: true) else { return nil }
        return VirtualMachine(vmid: vmid, stage2: t)
    }

    /// IPA -> PA mapping through stage 2.
    @discardableResult
    mutating func map(ipa: UInt64, to pa: PhysicalAddress, size: UInt64, _ attrs: MemoryAttributes) -> Bool {
        stage2.map(VirtualAddress(ipa), to: pa, size: size, attrs)
    }

    /// VTCR_EL2 for a 40-bit IPA, 16 KB granule, start at level 1.
    static var vtcr: UInt64 {
        var v: UInt64 = 64 - ipaBits             // T0SZ = 24
        v |= 2 << 6                              // SL0: level 1
        v |= 1 << 8 | 1 << 10                    // IRGN0/ORGN0 WBWA
        v |= 3 << 12                             // SH0 inner
        v |= 2 << 14                             // TG0 16 KB
        v |= 2 << 16                             // PS 40 bits
        v |= 1 << 31                             // RES1
        return v
    }

    var vttbr: UInt64 { stage2.root.raw | (vmid << 48) }

    func activateStage2() {
        SysReg.vtcrEL2 = Self.vtcr
        SysReg.vttbrEL2 = vttbr
        CPU.isb()
        CPU.TLB.invalidateStage12()
        SysReg.hcrEL2 = SysReg.hcrEL2 | 1 << 0     // VM
        CPU.isb()
    }

    static func deactivateStage2() {
        SysReg.hcrEL2 = SysReg.hcrEL2 & ~UInt64(1 << 0)
        CPU.isb()
        SysReg.vttbrEL2 = 0
        CPU.TLB.invalidateAllGuests()
    }

    /// Run the vCPU until it exits. Uses the EL1 world set up by Hypervisor.
    mutating func run() -> VMExit {
        vcpu.exit = .none
        Hypervisor.current = self
        activateStage2()
        let code = Hypervisor.runAtEL1(entry: vcpu.entry, arg: vcpu.arg) ?? UInt64.max
        Self.deactivateStage2()
        // Hypervisor.current carries the trap bookkeeping back.
        if let cur = Hypervisor.current { vcpu = cur.vcpu }
        Hypervisor.current = nil
        if vcpu.exit == .none { vcpu.exit = .hypercallExit; vcpu.exitCode = code }
        return vcpu.exit
    }
}

extension Hypervisor {
    /// The VM whose vCPU is currently running at EL1 (trap handlers update it).
    nonisolated(unsafe) static var current: VirtualMachine? = nil

    /// Data abort from EL1 while stage 2 is on. Emulates MMIO inside the VM's
    /// MMIO window (loads return 0xdeadbeef, stores are logged); anything else
    /// ends the run.
    static func handleStage2DataAbort(_ f: ExceptionFrame) {
        let hpfar = sysreg_read_hpfar_el2()
        let ipa = ((hpfar >> 4) << 12) | (f.far & 0xfff)
        let iss = f.esr & 0x1ff_ffff
        let isv = iss & (1 << 24) != 0
        let sas = (iss >> 22) & 0x3                 // access size: 0=8,1=16,2=32,3=64 bit
        let srt = Int((iss >> 16) & 0x1f)
        let isWrite = iss & (1 << 6) != 0
        let dfsc = iss & 0x3f

        guard var vm = current else { Console.writeLine("EL2: stage-2 abort with no VM"); CPU.halt() }
        let inMMIO = vm.mmioSize > 0 && ipa >= vm.mmioIPA && ipa < vm.mmioIPA + vm.mmioSize
        if inMMIO && (dfsc >> 2) == 1 {             // translation fault in the traced window
            // Access shape: from the syndrome when ISV==1, else decode the
            // faulting instruction (guest PC is identity-reachable in the demo;
            // a real guest under VHE needs a stage-1 translation of f.elr).
            var isW = isWrite, bytes = UInt64(1) << sas, rt = srt, rt2 = -1
            var isPair = false, doSignExtend = false, is32 = false
            var wbReg = -1
            var wbDelta: Int64 = 0
            if !isv {
                let insn = UnsafePointer<UInt32>(bitPattern: UInt(f.elr))!.pointee
                guard let d = DecodedAccess.decode(insn, isWrite: isWrite) else {
                    Console.write("EL2: MMIO insn not decoded 0x"); Console.writeHex(UInt64(insn), digits: 8)
                    Console.write(" at "); Console.writeHex(f.elr); Console.putByte(0x0a)
                    vm.vcpu.exit = .stage2Fault
                    vm.vcpu.faultIPA = ipa; vm.vcpu.faultESR = f.esr; vm.vcpu.faultELR = f.elr
                    current = vm
                    cpu_el2_resume(VMExit.stage2Fault.rawValue)
                    return
                }
                isW = d.kind == .store; bytes = UInt64(d.bytes); rt = d.rt; rt2 = d.rt2
                isPair = d.isPair; doSignExtend = d.signExtend; is32 = d.is32
                wbReg = d.writebackReg; wbDelta = d.writebackDelta
            }
            let pa = vm.mmioPA.raw + (ipa - vm.mmioIPA)
            if isW {
                if isPair {
                    let half = bytes / 2
                    let v0 = rt == 31 ? 0 : masked(f.x(rt), half)
                    let v1 = rt2 == 31 ? 0 : masked(f.x(rt2), half)
                    replayStore(pa, half, v0); replayStore(pa + half, half, v1)
                    traceEvent(write: true, ipa: ipa, pa: pa, bytes: half, value: v0, pc: f.elr, log: vm.traceLog)
                    traceEvent(write: true, ipa: ipa + half, pa: pa + half, bytes: half, value: v1, pc: f.elr, log: vm.traceLog)
                } else {
                    let v = rt == 31 ? 0 : masked(f.x(rt), bytes)
                    replayStore(pa, bytes, v)
                    traceEvent(write: true, ipa: ipa, pa: pa, bytes: bytes, value: v, pc: f.elr, log: vm.traceLog)
                }
                vm.vcpu.mmioWrites += 1
            } else {
                if isPair {
                    let half = bytes / 2
                    let v0 = replayLoad(pa, half), v1 = replayLoad(pa + half, half)
                    if rt != 31 { f.setX(rt, v0) }
                    if rt2 != 31 { f.setX(rt2, v1) }
                    traceEvent(write: false, ipa: ipa, pa: pa, bytes: half, value: v0, pc: f.elr, log: vm.traceLog)
                    traceEvent(write: false, ipa: ipa + half, pa: pa + half, bytes: half, value: v1, pc: f.elr, log: vm.traceLog)
                } else {
                    var v = replayLoad(pa, bytes)
                    if doSignExtend { v = signExtendValue(v, bytes, to32: is32) }
                    if rt != 31 { f.setX(rt, v) }
                    traceEvent(write: false, ipa: ipa, pa: pa, bytes: bytes, value: v, pc: f.elr, log: vm.traceLog)
                }
                vm.vcpu.mmioReads += 1
            }
            if wbReg >= 0 && wbReg != 31 { f.setX(wbReg, f.x(wbReg) &+ UInt64(bitPattern: wbDelta)) }
            current = vm
            f.elr = f.elr + 4                       // step over the faulting instruction
            return
        }

        Console.writeLine("EL2: unhandled stage-2 data abort")
        Console.write("  IPA  = "); Console.writeHex(ipa); Console.putByte(0x0a)
        Console.write("  ESR  = "); Console.writeHex(f.esr)
        Console.write("  DFSC="); Console.writeHex(dfsc, digits: 2)
        Console.write(isWrite ? "  write" : "  read"); Console.putByte(0x0a)
        Console.write("  ELR  = "); Console.writeHex(f.elr); Console.putByte(0x0a)
        vm.vcpu.exit = .stage2Fault
        vm.vcpu.faultIPA = ipa; vm.vcpu.faultESR = f.esr; vm.vcpu.faultELR = f.elr
        current = vm
        cpu_el2_resume(VMExit.stage2Fault.rawValue)
    }

    static func handleGuestInstructionAbort(_ f: ExceptionFrame) {
        let hpfar = sysreg_read_hpfar_el2()
        let ipa = ((hpfar >> 4) << 12) | (f.far & 0xfff)
        Console.write("EL2: guest instruction abort, IPA "); Console.writeHex(ipa); Console.putByte(0x0a)
        if var vm = current {
            vm.vcpu.exit = .instructionAbort
            vm.vcpu.faultIPA = ipa; vm.vcpu.faultESR = f.esr; vm.vcpu.faultELR = f.elr
            current = vm
        }
        cpu_el2_resume(VMExit.instructionAbort.rawValue)
    }

    // MARK: - MMIO trace replay helpers

    /// `v` truncated to `bytes` (1/2/4/8) — the value a store of that width moves.
    static func masked(_ v: UInt64, _ bytes: UInt64) -> UInt64 {
        bytes >= 8 ? v : v & ((UInt64(1) << (bytes * 8)) - 1)
    }

    /// Real volatile load at a physical address, at the access width.
    static func replayLoad(_ pa: UInt64, _ bytes: UInt64) -> UInt64 {
        switch bytes {
        case 1:  return UInt64(VolatileMappedRegister<UInt8>(unsafeBitPattern: UInt(pa)).load())
        case 2:  return UInt64(VolatileMappedRegister<UInt16>(unsafeBitPattern: UInt(pa)).load())
        case 4:  return UInt64(VolatileMappedRegister<UInt32>(unsafeBitPattern: UInt(pa)).load())
        default: return VolatileMappedRegister<UInt64>(unsafeBitPattern: UInt(pa)).load()
        }
    }

    /// Real volatile store at a physical address, at the access width.
    static func replayStore(_ pa: UInt64, _ bytes: UInt64, _ v: UInt64) {
        switch bytes {
        case 1:  VolatileMappedRegister<UInt8>(unsafeBitPattern: UInt(pa)).store(UInt8(truncatingIfNeeded: v))
        case 2:  VolatileMappedRegister<UInt16>(unsafeBitPattern: UInt(pa)).store(UInt16(truncatingIfNeeded: v))
        case 4:  VolatileMappedRegister<UInt32>(unsafeBitPattern: UInt(pa)).store(UInt32(truncatingIfNeeded: v))
        default: VolatileMappedRegister<UInt64>(unsafeBitPattern: UInt(pa)).store(v)
        }
    }

    /// Sign-extend a `bytes`-wide value to 64 bits (LDRSx); `to32` masks it to
    /// the 32-bit destination form.
    static func signExtendValue(_ v: UInt64, _ bytes: UInt64, to32: Bool) -> UInt64 {
        let shift = UInt64(64) - bytes * 8
        var s = UInt64(bitPattern: (Int64(bitPattern: v << shift)) >> shift)
        if to32 { s &= 0xffff_ffff }
        return s
    }

    /// Record one traced access to the ring, and echo it to the console when
    /// `log` is set (the `trace` command; `vm` stays quiet and uses `trace dump`).
    static func traceEvent(write: Bool, ipa: UInt64, pa: UInt64, bytes: UInt64, value: UInt64, pc: UInt64, log: Bool) {
        MMIOTraceLog.record(pc: pc, ipa: ipa, pa: pa, size: bytes, value: value, write: write)
        if log {
            Console.write(write ? "TRACE W " : "TRACE R ")
            Console.write("pc="); Console.writeHex(pc, digits: 10)
            Console.write(" ipa="); Console.writeHex(ipa, digits: 10)
            Console.write(" pa="); Console.writeHex(pa, digits: 10)
            Console.write(" sz="); Console.writeDecimal(bytes)
            Console.write(" val="); Console.writeHex(value); Console.putByte(0x0a)
        }
    }

    /// Build and run the demo VM: identity stage-2 for host RAM + UART, a
    /// guest RAM window at 2 GB, and a traced MMIO window at 0x9000_0000 backed
    /// by a scratch page. `verbose` logs every traced access (`trace` command).
    static func runDemoVM(verbose: Bool = false) {
        guard var vm = VirtualMachine.create(vmid: 1) else { Console.writeLine("vm: no pages"); return }
        let ramPages: UInt64 = 8
        guard let backing = PageAllocator.allocate(pages: ramPages) else { Console.writeLine("vm: no pages"); return }
        vm.guestRAMIPA = 0x8000_0000
        vm.guestRAMPA = backing
        vm.guestRAMSize = ramPages * PageAllocator.pageSize
        vm.mmioIPA = 0x9000_0000
        vm.mmioSize = 0x4000
        guard let mmioBacking = PageAllocator.allocate(pages: 1) else {
            Console.writeLine("vm: no pages"); PageAllocator.free(backing, pages: ramPages); return
        }
        vm.mmioPA = mmioBacking
        vm.traceLog = verbose
        // Seed the backing so the guest's first MMIO read returns a real value
        // (proves the read is replayed against real memory, not faked).
        UnsafeMutablePointer<UInt64>(bitPattern: UInt(mmioBacking.raw))!.pointee = 0xa5a5_1234

        var ok = vm.map(ipa: Platform.deviceBase.raw, to: Platform.deviceBase, size: Platform.deviceSize, .device)
        ok = ok && vm.map(ipa: Platform.ramBase.raw, to: Platform.ramBase, size: Platform.ramSize, .normalRWX)
        ok = ok && vm.map(ipa: vm.guestRAMIPA, to: backing, size: vm.guestRAMSize, .normalRW)
        guard ok else { Console.writeLine("vm: stage-2 map failed"); return }

        // The guest shares the host stage-1 identity table, which only covers
        // host RAM. Give it stage-1 entries for its IPA windows while it runs.
        guard let s1 = MMU.kernelTable,
              s1.map(VirtualAddress(vm.guestRAMIPA), to: PhysicalAddress(vm.guestRAMIPA), size: vm.guestRAMSize, .normalRW),
              s1.map(VirtualAddress(vm.mmioIPA), to: PhysicalAddress(vm.mmioIPA), size: vm.mmioSize, .device)
        else { Console.writeLine("vm: stage-1 window map failed"); return }
        defer {
            s1.unmap(VirtualAddress(vm.guestRAMIPA), size: vm.guestRAMSize)
            s1.unmap(VirtualAddress(vm.mmioIPA), size: vm.mmioSize)
            CPU.TLB.invalidateAllEL2()
        }
        CPU.TLB.invalidateAllEL2()

        vm.vcpu.entry = cpu_function_address_guest_demo()
        vm.vcpu.arg = vm.guestRAMIPA
        Console.write("EL2: VM"); Console.writeDecimal(vm.vmid)
        Console.write(" VTTBR="); Console.writeHex(vm.vttbr)
        Console.write(" VTCR="); Console.writeHex(VirtualMachine.vtcr); Console.putByte(0x0a)
        Console.write("EL2: guest RAM IPA "); Console.writeHex(vm.guestRAMIPA, digits: 10)
        Console.write(" -> PA "); Console.writeHex(backing.raw, digits: 10)
        Console.write(", MMIO IPA "); Console.writeHex(vm.mmioIPA, digits: 10); Console.putByte(0x0a)

        MMIOTraceLog.reset()            // arm the ring off the fault path
        let exit = vm.run()

        Console.write("EL2: VM exit "); Console.writeDecimal(exit.rawValue)
        switch exit {
        case .hypercallExit: Console.write(" (hypercall exit, code "); Console.writeHex(vm.vcpu.exitCode, digits: 4); Console.write(")")
        case .stage2Fault: Console.write(" (stage-2 fault at IPA "); Console.writeHex(vm.vcpu.faultIPA); Console.write(")")
        case .instructionAbort: Console.write(" (instruction abort)")
        default: break
        }
        Console.putByte(0x0a)
        Console.write("EL2: MMIO reads "); Console.writeDecimal(vm.vcpu.mmioReads)
        Console.write(", writes "); Console.writeDecimal(vm.vcpu.mmioWrites); Console.putByte(0x0a)
        // What the guest left in its RAM, read through the host identity map.
        let p = UnsafePointer<UInt64>(bitPattern: UInt(backing.raw))!
        Console.write("EL2: guest RAM[0] = "); Console.writeHex(p[0])
        Console.write("  RAM[1] = "); Console.writeHex(p[1]); Console.putByte(0x0a)
        // The traced MMIO backing: the guest's stores landed here for real.
        let m = UnsafePointer<UInt64>(bitPattern: UInt(mmioBacking.raw))!
        Console.write("EL2: MMIO backing [+0x08] = "); Console.writeHex(m[1])
        Console.write("  [+0x10] = "); Console.writeHex(m[2]); Console.putByte(0x0a)
        PageAllocator.free(backing, pages: ramPages)
        PageAllocator.free(mmioBacking, pages: 1)
    }
}

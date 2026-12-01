// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// polar-boot entry point. Reached from Assembly/entry.S on core 0 with the
// stack set up and .bss cleared. `dtb` is whatever the loader left in x0
// (QEMU passes 0 for ELF payloads; a DTB pointer for Linux Images).

import _Volatile

/// One character straight at the dockchannel, before anything has been
/// discovered and without depending on a single thing being set up.
///
/// This exists because the tool that is supposed to answer "how far did it
/// get" does not work on this desk. `EARLY_DEBUG=1` in `Assembly/entry.S`
/// writes to the s5l UART at 0x235200000, whereas a debug cable wired to the
/// **dockchannel** at 0x23d128000 will see nothing until Swift brings up the
/// `Console.setup()` is completely silent and there is nothing to bisect with.
///
/// Dockchannel needs no initialisation: wait for room at +0x4014, write the
/// byte at +0x4004. The wait is bounded, so this cannot wedge a machine where
/// nothing is listening.
///
/// The address is a constant per SoC on purpose — reading it out of the ADT
/// is exactly the work being bisected — but it is not one constant: t8142
/// moved the whole arm-io window, so the M1's 0x23d128000 is some other
/// block there. `AppleSoC` picks the address by MIDR, which costs one system
/// register read and no memory.
/// MIDR's implementer field: 'A' (0x61) is Apple, 0x41 is ARM. Available before
/// anything has been discovered, which is what makes it usable this early.
var isAppleSilicon: Bool { (CPU.midr >> 24) & 0xff == 0x61 }
/// The addresses this core's SoC uses, or the M1's for a core the table does
/// not know.
var earlySoC: AppleSoC { AppleSoC.identify(CPU.midr) ?? AppleSoC.fallback }

@inline(never)
func earlyMark(_ c: UInt8) {
    // Apple silicon only, checked by MIDR implementer ('A' = 0x61). The address
    // below is a real device there and **nothing at all** on QEMU's virt
    // machine, where a store to it with the MMU off is a data abort taken
    // before any vectors exist — the image dies without a word. That is not a
    // hypothetical: adding these marks turned the entire QEMU suite silent,
    // banner and all, which is the same symptom as the hardware fault being
    // chased and cost a cycle of blaming the wrong change.
    guard isAppleSilicon else { return }
    let base: UInt = earlySoC.dockChannel
    let free = VolatileMappedRegister<UInt32>(unsafeBitPattern: base + 0x4014)
    let tx = VolatileMappedRegister<UInt32>(unsafeBitPattern: base + 0x4004)
    var spins = 0
    while free.load() == 0 {
        spins += 1
        if spins > 1_000_000 { return }
    }
    tx.store(UInt32(c))
}

/// A 64-bit value in hex, through `earlyMark`. The only way to see an address
/// before a fault on that address kills the image: the MMU is off, so reading
/// somewhere unmapped is a data abort, and `Exception.install()` has not run —
/// there are no vectors, so the machine simply stops with nothing on screen.
func earlyHex(_ v: UInt64) {
    var shift = 60
    while shift >= 0 {
        let d = UInt8((v >> UInt64(shift)) & 0xf)
        earlyMark(d < 10 ? 0x30 &+ d : 0x61 &+ d &- 10)
        shift -= 4
    }
    earlyMark(UInt8(ascii: " "))
}

@_cdecl("entry")
public func entry(dtb: UInt) -> Never {
    // A: Swift is running, so entry.S relocated us and the stack is good.
    earlyMark(UInt8(ascii: "A"))

    // A sane HCR_EL2, unconditionally, exactly as m1n1 does it
    // (`src/exception.c`). **iBoot does not set this and m1n1 always did** —
    // every run before this one inherited E2H=1 from m1n1 without ever
    // configuring it, because the block that sets it is `#if VHE`, a QEMU-only
    // build flag that is not compiled into the hardware image at all.
    //
    // Unconditional on purpose: m1n1 does not test what it was handed either.
    // Writing the value that is already there costs nothing, and it is the only
    // approach that is correct from *any* starting state.
    // Apple silicon only. Those cores always implement VHE and iBoot leaves E2H
    // clear, so setting it is both safe and necessary. QEMU's virt machine with
    // `-cpu max` implements VHE too, but it is *tested* both ways — the default
    // build non-VHE, the `VHE=1` target with E2H forced on — and setting it
    // here unconditionally would collapse those into one configuration and lose
    // the non-VHE coverage. It also changes SCTLR_EL2, which the QEMU suite
    // asserts on exactly.
    if isAppleSilicon && CPU.currentEL == .el2 {
        let api: UInt64 = 1 << 41, apk: UInt64 = 1 << 40, tea: UInt64 = 1 << 37
        let e2h: UInt64 = 1 << 34, rw: UInt64 = 1 << 31, tge: UInt64 = 1 << 27
        let amo: UInt64 = 1 << 5, imo: UInt64 = 1 << 4, fmo: UInt64 = 1 << 3
        SysReg.hcrEL2 = api | apk | tea | e2h | rw | tge | amo | imo | fmo
        CPU.isb()
    }
    earlyMark(UInt8(ascii: "H"))
    // x0 as the loader left it. Under m1n1 this was m1n1's *reconstructed*
    // boot_args; from iBoot it is iBoot's own, and the two have never been
    // compared on this machine.
    earlyHex(UInt64(dtb))

    // A console and exception vectors *before* anything is discovered.
    //
    // Until now the first fault of a boot was invisible: `Console.setup()` ran
    // after `Platform.discover`, and `Exception.install()` after that, so any
    // abort inside discovery jumped to whatever VBAR_EL2 happened to hold and
    // the machine simply stopped — no register dump, no address, nothing. That
    // turned one bad load into a whole debugging cycle per letter.
    //
    // The dockchannel needs no configuration and its address is fixed per SoC,
    // so it can stand in until the ADT says where things really are; `Console`
    // is set up again below with what the tree reports. Anything that faults
    // from here on prints ESR, FAR and the registers.
    if isAppleSilicon {
        Platform.uartKind = .none              // no s5l address known yet
        Platform.dockChannelBase = earlySoC.dockChannel
        Console.setup()
        Exception.install()
        Console.writeLine("")
        Console.writeLine("early console up, vectors installed")
    }

    // Tree only: boot_args, the ADT, arm-io's ranges, where the two UARTs are.
    // All ordinary memory reads; nothing here goes near a device register.
    // It marks B, C, D, E as it goes.
    Platform.discover(bootPointer: UInt64(dtb))
    earlyMark(UInt8(ascii: "F"))
    Console.setup()

    // Take the panel the moment we have one, before anything else is probed.
    //
    // Until this, a hand-over that worked and one that died looked identical
    // from the front of the machine: iBoot's white Apple stays on screen either
    // way, because nothing turns it off — and on a machine with no probe
    // attached that logo is the only thing there is to go on. Now the screen
    // changes the instant we take over, and a white Apple means the boot object
    // never got this far.
    //
    // Straight to the physical address iBoot left in boot_args, with the MMU
    // still off: these are aligned 32-bit stores, and `prepare()` is not called
    // because it wants a page allocator that does not exist yet.
    if let panel = Framebuffer.discover() {
        let background: UInt32 = 0x0f2b46
        Framebuffer.current = panel
        panel.clear(rgb: background)
        if !panel.drawSplash() { panel.drawTestPattern() }
        BootStrip.begin()
        BootStrip.mark(.panel)
        // The other frames, if the build carries any — only on the way in from
        // iBoot's white Apple. A tree-booted image is somebody's payload and
        // leaves their panel alone.
        #if SPLASH_ANIMATION
        if Platform.source == .iboot { SplashAnimation.start(on: panel, background: background) }
        #endif
    }

    Console.writeLine("")
    Console.writeLine("Hello Swift")
    // Only now the devices — the watchdog, the AIC, the power manager. These
    // read MMIO, and a power-gated block on this SoC hangs rather than
    // aborting, so they happen where a hang is visible rather than silent.
    Console.writeLine("devices   =")
    Platform.discoverDevices()
    BootStrip.mark(.devices)
    Console.writeLine(Build.version)

    Console.write("CurrentEL = EL")
    Console.writeDecimal(CPU.currentEL.rawValue)
    Console.putByte(UInt8(ascii: "\n"))
    Console.write("MIDR_EL1  = "); Console.writeHex(CPU.midr)
    if let core = AppleCore.identify(CPU.midr) {
        Console.write("  Apple "); Console.write(core.name); Console.write(" ("); Console.write(core.soc); Console.write(")")
    }
    Console.putByte(UInt8(ascii: "\n"))
    Console.write("MPIDR_EL1 = "); Console.writeHex(CPU.mpidr); Console.putByte(UInt8(ascii: "\n"))
    Console.write("MMFR0     = "); Console.writeHex(SysReg.idAA64MMFR0); Console.putByte(UInt8(ascii: "\n"))
    Console.write("CNTFRQ    = "); Console.writeDecimal(SysReg.cntfrq); Console.writeLine(" Hz")
    Console.write("DTB       = "); Console.writeHex(UInt64(dtb)); Console.putByte(UInt8(ascii: "\n"))
    Console.write("image     = "); Console.writeHex(Platform.imageStart.raw)
    Console.write(" .. "); Console.writeHex(Platform.imageEnd.raw); Console.putByte(UInt8(ascii: "\n"))
    Platform.describe()

#if VHE
    // Exercise the VHE path the Apple cores force on us, on QEMU where we
    // start at EL2 with E2H clear.
    if CPU.currentEL == .el2 && SysReg.hcrEL2 & (1 << 34) == 0 {
        // Match what m1n1 hands us on Apple hardware: E2H and TGE both set.
        SysReg.hcrEL2 = SysReg.hcrEL2 | (1 << 34) | (1 << 27)
        CPU.isb()
        Console.writeLine("VHE enabled for this build (E2H=1, TGE=1)")
    }
#endif

    Exception.install()
    Console.write("VBAR      = "); Console.writeHex(Exception.vectorBase); Console.writeLine("  (vectors installed)")

    Console.writeLine("Testing BRK...")
    CPU.brk()
    Console.writeLine("BRK resumed OK")

    // What a payload may use, before anything carves any of it off the top.
    // Only iBoot's boot_args tell the truth about RAM; a tree we were handed
    // already describes the machine, and nothing carves there.
    if Platform.source == .iboot {
        TopOfMemory.start(base: Platform.ramBase.raw, size: Platform.ramSize)
    }

    // Phase 2: page allocator over RAM after the image, identity map, MMU on.
    // Measure whatever is appended to the image *before* the allocator exists,
    // because the allocator's bitmap goes at the first free page after the
    // image and that is precisely where the payloads are.
    Platform.payloadEnd = Loader.appendedExtent()

    PageAllocator.initialize(start: Platform.ramBase, end: Platform.ramBase + Platform.ramSize,
                             image: Platform.imageStart, imageEnd: Platform.imageEnd,
                             bitmapPage: Platform.firstFreePageAfterImage)
    if Platform.payloadEnd > Platform.imageEnd.raw {
        PageAllocator.reserve(Platform.imageEnd,
                              size: Platform.payloadEnd &- Platform.imageEnd.raw)
        Console.write("payloads  = "); Console.writeHex(Platform.imageEnd.raw)
        Console.write(" .. "); Console.writeHex(Platform.payloadEnd); Console.putByte(0x0a)
    }
    if let fdt = Platform.dtb {
        PageAllocator.reserve(PhysicalAddress(Platform.dtbAddress), size: UInt64(fdt.totalSize))
        fdt.forEachReservation { a, s in PageAllocator.reserve(PhysicalAddress(a), size: s) }
    }
    if let args = Platform.bootArgs {
        // The loader owns both sides of us: below the image it places the
        // device tree and firmware blobs (m1n1's hypervisor: ADT + trust
        // cache), above it boot_args, SEPFW and friends up to
        // topOfKernelData. Keep the whole span out of the allocator.
        if Platform.imageStart.raw > Platform.ramBase.raw {
            PageAllocator.reserve(Platform.ramBase, size: Platform.imageStart.raw - Platform.ramBase.raw)
        }
        if args.topOfKernelData > Platform.imageEnd.raw {
            PageAllocator.reserve(Platform.imageEnd, size: args.topOfKernelData &- Platform.imageEnd.raw)
        }
        PageAllocator.reserve(PhysicalAddress(args.deviceTreePhysical), size: UInt64(args.deviceTreeLength))
    }
    if Heap.initialize() { Console.writeLine("heap      = ready") } else { Console.writeLine("heap      = FAILED") }
    Console.write("allocator = "); Console.writeHex(PageAllocator.regionBase.raw)
    Console.write(", "); Console.writeDecimal(PageAllocator.pageCount); Console.writeLine(" pages")
    BootStrip.mark(.allocator)

    // Everything that comes off the top of RAM, in m1n1's order, before any
    // tree is prepared — the addresses are the tree's and the order decides
    // them. Then the console starts keeping a copy of itself where a payload
    // will be able to read it.
    if Platform.source == .iboot {
        TopOfMemoryPlan.carveAll(adt: Platform.adt)
        if let (base, size) = LogBuffer.region() {
            Console.attachLog(at: base, size: size)
            Console.write("log       = "); Console.writeHex(base)
            Console.write(" + "); Console.writeHex(size, digits: 8); Console.putByte(0x0a)
        }
    }

    BootStrip.mark(.carve)
    BootStrip.mark(.mmu, BootStrip.yellow)
    if MMU.enableIdentityMap() {
        // The panel through the new tables, non-cacheable, before anything
        // is drawn: on the J813 the framebuffer lies outside the RAM window
        // the identity map covers, so until `prepare()` maps it the row
        // cannot be reached at all (the first run left cell 5 yellow for
        // exactly that reason). The splash stepper does the same on its own
        // first tick and goes quiet if it cannot; here the answer is on the
        // panel either way.
        let remapped = Framebuffer.current?.prepare()
        BootStrip.mark(.mmu)
        if let remapped { BootStrip.mark(.remap, remapped ? BootStrip.green : BootStrip.red) }
        Console.writeLine("MMU enabled")
    } else {
        BootStrip.mark(.mmu, BootStrip.red)
        Console.writeLine("MMU enable FAILED")
    }
    MMU.dumpState()
    Platform.quietenWatchdog()
    BootStrip.mark(.watchdog)

    // Software walk vs. expectations.
    checkTranslation(VirtualAddress(Platform.uartBase == 0 ? 0 : UInt64(Platform.uartBase)), expect: .device)
    checkTranslation(VirtualAddress(Platform.imageStart.raw), expect: .normal)
    checkTranslation(VirtualAddress(PageAllocator.regionBase.raw + 0x1234), expect: .normal)
    Console.writeLine("walk 0x40000000:")
    MMU.kernelTable?.dumpWalk(VirtualAddress(0x4000_0000))

    // Touch memory through the enabled MMU (cached, normal).
    if let scratch = PageAllocator.allocate() {
        let p = UnsafeMutablePointer<UInt64>(bitPattern: UInt(scratch.raw))!
        p[0] = 0xdead_beef_cafe_f00d
        Console.write("scratch   = "); Console.writeHex(scratch.raw)
        Console.write(" -> "); Console.writeHex(p[0]); Console.putByte(UInt8(ascii: "\n"))
        PageAllocator.free(scratch)
    }
    BootStrip.mark(.translate)

#if SELFTEST
    // Access an unmapped VA: expect a translation fault (Data abort) and halt.
    let unmapped: UInt64 = 0x0000_0001_0000_0000        // 4 GB, above RAM
    Console.writeLine("Selftest: load from unmapped VA (expect translation fault)")
    let bad = VolatileMappedRegister<UInt64>(unsafeBitPattern: UInt(unmapped))
    Console.writeHex(bad.load())
    Console.writeLine("Selftest FAILED: load did not fault")
#endif

#if DEBUG_RX
    // Probe: watch the UART for 6 s, report FR changes and received bytes.
    Console.writeLine("RX probe start")
    let fr = VolatileMappedRegister<UInt32>(unsafeBitPattern: Platform.uartBase + 0x18)
    let ris = VolatileMappedRegister<UInt32>(unsafeBitPattern: Platform.uartBase + 0x3c)
    let cr = VolatileMappedRegister<UInt32>(unsafeBitPattern: Platform.uartBase + 0x30)
    Console.write("CR="); Console.writeHex(UInt64(cr.load()), digits: 4); Console.putByte(0x0a)
    var last: UInt32 = 0xffff_ffff
    let t0 = SysReg.cntpct
    while SysReg.cntpct - t0 < SysReg.cntfrq * 6 {
        let f = fr.load()
        if f != last {
            Console.write("FR="); Console.writeHex(UInt64(f), digits: 4)
            Console.write(" RIS="); Console.writeHex(UInt64(ris.load()), digits: 4); Console.putByte(0x0a)
            last = f
        }
        if let b = Console.pollByte() { Console.write("byte "); Console.writeHex(UInt64(b), digits: 2); Console.putByte(0x0a) }
    }
    Console.writeLine("RX probe end")
#endif
    Interrupts.initialize()
    BootStrip.mark(.interrupts)
    Console.write("irq       = "); Console.writeLine(Interrupts.controllerName)

    // M6 displays are default-on. Allow a slower boot so the screen and
    // console are usable before the payload; hdmi=0 / dp=0 are opt-outs.
    // Each hardware entry point is a no-op on other SoCs. Run each path once,
    // including legacy DPLIGHT builds, so explicit opt-outs remain effective.
    let lights = Loader.appendedPayloads(announce: false)
    if lights.lightHDMI { Monitor.lightHDMIAtBoot() }
    if lights.lightDP { Monitor.lightDisplaysAtBoot() }

    // What a stage 2 on the ESP is for: boot what was appended to this image,
    // the way m1n1's `payload_run()` does. Nothing comes back from that. An
    // image handed over by a probe has nothing appended — `Tools/padimage.py`
    // zero-fills to image_size and four zero bytes are the terminator — so the
    // normal case is that this returns immediately and somebody gets a prompt.
    Loader.bootAppendedPayloads()

    if let port = Loader.appendedPayloads(announce: false).gadgetPort {
        USBGadget.start(portIndex: port)
    }

    BootStrip.mark(.monitor)
    Monitor.run()
}

private func checkTranslation(_ va: VirtualAddress, expect: MemoryType) {
    Console.write("translate "); Console.writeHex(va.raw); Console.write(" -> ")
    guard let r = MMU.translate(va) else { Console.writeLine("UNMAPPED"); return }
    Console.writeHex(r.physical.raw)
    Console.write("  L"); Console.writeDecimal(UInt64(r.level))
    Console.write(r.entry.memoryType == .device ? " device" : " normal")
    Console.write(r.entry.isWritable ? " RW" : " RO")
    Console.write(r.entry.isExecutable ? " X" : " XN")
    Console.writeLine(r.physical.raw == va.raw && r.entry.memoryType == expect ? "  ok" : "  MISMATCH")
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Platform description: discovered from the DTB handed over in x0, with
// QEMU virt defaults when there is none (e.g. an ELF loaded by -kernel).

@_extern(c, "cpu_image_start") func cpu_image_start() -> UInt64
@_extern(c, "cpu_image_end")   func cpu_image_end() -> UInt64

enum UARTKind { case pl011, s5l, none }
/// Where the description came from. `.bare` is Apple silicon entered with
/// nothing in x0 — iBoot's `go`, a probe writing the image into RAM and
/// jumping to it — where the only facts are the ones every Apple SoC shares.
enum PlatformSource { case defaults, fdt, iboot, bare }

enum Platform {
    nonisolated(unsafe) static var ramBase = PhysicalAddress(0x4000_0000)
    nonisolated(unsafe) static var ramSize: UInt64 = 0x4000_0000
    /// MMIO window mapped as device memory (QEMU: everything below RAM).
    nonisolated(unsafe) static var deviceBase = PhysicalAddress(0)
    nonisolated(unsafe) static var deviceSize: UInt64 = 0x4000_0000
    nonisolated(unsafe) static var uartBase: UInt = 0x0900_0000
    nonisolated(unsafe) static var uartKind: UARTKind = .pl011
    nonisolated(unsafe) static var dtb: FDT? = nil
    nonisolated(unsafe) static var dtbAddress: UInt64 = 0
    nonisolated(unsafe) static var fromDTB = false
    nonisolated(unsafe) static var source: PlatformSource = .defaults
    nonisolated(unsafe) static var bootArgs: BootArgs? = nil
    /// `.bare` only: the SoC whose addresses were taken, nil when MIDR named
    /// a core the table has no entry for and `AppleSoC.fallback` was used.
    nonisolated(unsafe) static var bareSoC: AppleSoC? = nil
    nonisolated(unsafe) static var adt: ADT? = nil
    /// The arm-io bus node and the parent base of its first window. Device
    /// `reg` values are child-bus addresses: resolve them through
    /// `ADT.resolve(_:through:)`, not by adding this.
    nonisolated(unsafe) static var armIOBase: UInt64 = 0
    nonisolated(unsafe) static var armIO: ADT.Node? = nil
    /// arm-io's `compatible` ("arm-io,t8103", "arm-io,t8120"): the SoC, as the
    /// tree names it. nil without a tree.
    nonisolated(unsafe) static var socCompatible: ADTProperty? = nil
    nonisolated(unsafe) static var watchdog: Watchdog? = nil
    nonisolated(unsafe) static var aic: AIC? = nil
    nonisolated(unsafe) static var pmgr: PMGR? = nil
    /// Seconds on the bring-up watchdog, 0 when it is off.
    nonisolated(unsafe) static var watchdogTimeout: UInt32 = 0
    /// AIC interrupt number of the console UART, from its ADT `interrupts`.
    nonisolated(unsafe) static var uartIRQ: UInt32? = nil
    /// Apple's other debug UART, when the tree has one. Which of the two a
    /// given cable reaches is a property of the desk, not of the machine, so
    /// the console writes to both.
    nonisolated(unsafe) static var dockChannelBase: UInt? = nil
    /// One past the last byte of whatever is appended to our image, or 0.
    ///
    /// Set once, before the page allocator exists, because the allocator's own
    /// bitmap goes at the first free page after the image — which is where the
    /// payloads start. See `Loader.appendedPayloads`.
    nonisolated(unsafe) static var payloadEnd: UInt64 = 0

    static var imageStart: PhysicalAddress { PhysicalAddress(cpu_image_start()) }
    static var imageEnd: PhysicalAddress { PhysicalAddress(cpu_image_end()) }

    /// x0 at entry is either a flattened device tree (Linux boot protocol:
    /// QEMU virt, m1n1 kboot) or XNU boot_args (iBoot, qemu-sptm -M darwin).
    static func discover(bootPointer addr: UInt64) {
        // The magic is peeked a byte at a time before `FDT` is allowed near the
        // address. `FDT.init?` opens with `loadUnaligned(as: UInt32.self)`,
        // which is a fine load once memory is Normal and an **alignment fault**
        // while the MMU is still off and everything is Device-nGnRnE. iBoot
        // does not align x0: 4-mod-8 on most boots and 0x805bdfefa — 2-mod-4 —
        // on one of them, where even the 32-bit magic read faults:
        //
        //     ESR = 0x96000021  FAR = 0x0000000805bdfefa   (== x0)
        //
        // A device tree is always big-endian 0xd00dfeed, so four byte loads
        // answer the question without touching anything wider.
        if addr != 0 {
            let magic = (UInt32(volatileByte(addr)) << 24)
                | (UInt32(volatileByte(addr &+ 1)) << 16)
                | (UInt32(volatileByte(addr &+ 2)) << 8)
                | UInt32(volatileByte(addr &+ 3))
            if magic == FDT.magic, let fdt = FDT(at: addr) {
                discover(fdt: fdt, at: addr); return
            }
            if let args = BootArgs(at: addr) { discover(bootArgs: args); return }
        }
        if isAppleSilicon { discoverBare() }
    }

    /// Apple silicon with nothing in x0: iBoot's recovery `go`, or a debug
    /// probe that wrote the image into RAM and pointed the PC at it. There is
    /// no tree to read, and the QEMU defaults — a PL011 at 0x09000000 — are a
    /// store into nothing here, so take the addresses `AppleSoC` has for the
    /// core MIDR names: the s5l UART `uart0`, the dockchannel, and where DRAM
    /// starts when public material says (t8103 and t8120: 0x800000000; t8142:
    /// nobody says, and that address is a PCIe window there).
    ///
    /// Without a DRAM base, RAM is taken to start at the gigabyte boundary
    /// below the image — we were loaded into RAM, wherever that is. How much
    /// there is nobody says either, so claim only what is needed: enough to
    /// cover the image and the allocator's bitmap, one gigabyte at least.
    /// Nothing here reads a device register: which SoC this is comes from
    /// MIDR, and the AIC, PMGR and watchdog stay undiscovered.
    private static func discoverBare() {
        source = .bare
        bareSoC = AppleSoC.identify(CPU.midr)
        let soc = bareSoC ?? AppleSoC.fallback
        uartBase = soc.uart0
        uartKind = .s5l
        dockChannelBase = soc.dockChannel
        ramBase = PhysicalAddress(soc.dramBase ?? (imageStart.raw & ~UInt64(0x3fff_ffff)))
        // The MMIO window: the arm-io range the two UARTs are in. 4 GB from
        // the 4 GB boundary below the dockchannel covers it on every SoC in
        // the table (0x200000000.. on t8103, 0x300000000.. on t8142).
        deviceBase = PhysicalAddress(UInt64(soc.dockChannel) & ~UInt64(0xffff_ffff))
        deviceSize = 0x1_0000_0000
        let needed = imageEnd.raw > ramBase.raw ? imageEnd.raw - ramBase.raw + 0x1000_0000 : 0
        ramSize = max(0x4000_0000, (needed + 0x0fff_ffff) & ~UInt64(0x0fff_ffff))
    }

    private static func discover(bootArgs args: BootArgs) {
        source = .iboot
        bootArgs = args
        ramBase = PhysicalAddress(args.physBase)
        ramSize = args.memSize
        // Every number the ADT address is computed from, before the read that
        // uses it. devtree is a *virtual* address in boot_args and is turned
        // into a physical one by `- virt_base + phys_base`; if any of the three
        // is not what we assume, the result is an unmapped address and the read
        // of it is where this stops.
        earlyMark(UInt8(ascii: "v")); earlyHex(args.virtBase)
        earlyMark(UInt8(ascii: "p")); earlyHex(args.physBase)
        earlyMark(UInt8(ascii: "d")); earlyHex(args.deviceTreeVirtual)
        earlyMark(UInt8(ascii: "P")); earlyHex(args.deviceTreePhysical)
        earlyMark(UInt8(ascii: "l")); earlyHex(UInt64(args.deviceTreeLength))
        guard let tree = ADT(at: args.deviceTreePhysical, size: Int(args.deviceTreeLength)) else {
            earlyMark(UInt8(ascii: "!"))          // no ADT: nothing below can work
            return
        }
        adt = tree
        earlyMark(UInt8(ascii: "B"))              // Apple's tree parsed
        // boot_args describes the RAM we may use (under the m1n1 hypervisor
        // that is only the region above its heap); the ADT's dram-* is the
        // whole DRAM and only a fallback.
        if args.physBase == 0 || args.memSize == 0, let chosen = tree.node(atPath: "chosen") {
            if let b = tree.property(chosen, "dram-base")?.u64 { ramBase = PhysicalAddress(b) }
            if let s = tree.property(chosen, "dram-size")?.u64 { ramSize = s }
        }
        if let armio = tree.node(atPath: "arm-io"), let (_, parent, size) = tree.ranges(armio) {
            deviceBase = PhysicalAddress(parent); deviceSize = size
            armIO = armio
            armIOBase = parent
            socCompatible = tree.property(armio, "compatible")
            earlyMark(UInt8(ascii: "C"))          // arm-io ranges resolved
            if let uart = tree.node(atPath: "arm-io/uart0"), let (b, _) = tree.reg(uart) {
                uartBase = UInt(tree.resolve(b, through: armio))
                uartKind = .s5l
            }
            earlyMark(UInt8(ascii: "D"))          // s5l UART located
            if let dock = tree.node(atPath: "arm-io/dockchannel-uart"), let (b, _) = tree.reg(dock) {
                dockChannelBase = UInt(tree.resolve(b, through: armio))
            }
            earlyMark(UInt8(ascii: "E"))          // dockchannel located
        }
    }

    /// The blocks whose registers we actually read: the watchdog, the interrupt
    /// controller, the power manager.
    ///
    /// **Separate from `discover` on purpose, and called after the console is
    /// up.** Everything above only reads Apple's device tree, which is ordinary
    /// memory; everything here touches MMIO, and reading a power-gated block on
    /// this SoC *hangs* — it does not abort. m1n1 has the same split: its
    /// `_start_c` brings the UART and dockchannel up immediately after it has
    /// the ADT pointer, and only then goes near a device.
    ///
    /// Doing it the other way round, as this did, means any such hang happens
    /// while nothing can print, and the machine is simply silent from the
    /// moment iBoot hands over.
    /// Turn iBoot's bring-up watchdog off, the way m1n1 does (`wdt_disable()`,
    /// src/main.c:161). Without it an idle prompt resets a couple of minutes in,
    /// every time.
    ///
    /// **Must run with the MMU on**, which is why it is not part of
    /// `discoverDevices`. The registers are not safe to touch blindly —
    /// qemu-sptm describes a watchdog it does not implement — and how an
    /// unimplemented one fails depends on the translation regime:
    ///
    /// | | MMU off (Device-nGnRnE) | MMU on, mapped device |
    /// |---|---|---|
    /// | count +0x10 | **hangs**, no exception to catch | external abort, `ISS=0x50`, catchable |
    /// | control +0x1c | hangs | hangs |
    ///
    /// So the pet is the probe and the disable follows only if it survived, and
    /// both happen after the MMU is up. Doing this before the MMU — which is
    /// where it naturally wanted to go, next to the rest of device discovery —
    /// hangs on the probe itself, with no abort and nothing on screen.
    static func quietenWatchdog() {
        guard let wdt = watchdog else { return }
        Console.write("wdt       = ")
        if ProbedAccess.attempt({ wdt.pet() }) {
            wdt.disable()
            Console.writeLine("off (iBoot left it armed)")
        } else {
            watchdog = nil
            Console.writeLine("described but not implemented, left alone")
        }
    }

    static func discoverDevices() {
        guard let tree = adt, let armio = armIO else { return }
        // Each step announces itself *before* it runs, not after. A probe that
        // hangs prints nothing on the way out, so a trailing "done" tells you
        // only that the previous step survived; the label has to be on screen
        // before the register is touched.
        Console.write("  watchdog ")
        watchdog = Watchdog.discover(tree, armIO: armio)
        // Found, not touched: see `Platform.quietenWatchdog`, which runs once
        // the MMU is on because that is the only place the probe works.
        Console.writeLine(watchdog == nil ? "absent" : "found")
        Console.write("  AIC ")
        aic = AIC.discover(tree, armIO: armio)
        Console.writeLine(aic == nil ? "absent" : "found")
        Console.write("  PMGR ")
        pmgr = PMGR.discover(tree, armIO: armio)
        Console.writeLine(pmgr == nil ? "absent" : "found")
        if let uart = tree.node(atPath: "arm-io/uart0"),
           let irqs = tree.property(uart, "interrupts"), let n = irqs.u32(at: 0) {
            uartIRQ = n
        }
    }

    /// Fill in from the DTB; keep defaults for anything missing.
    private static func discover(fdt: FDT, at addr: UInt64) {
        dtbAddress = addr
        dtb = fdt
        fromDTB = true
        source = .fdt

        if let mem = fdt.child(fdt.root, deviceType: "memory"), let (a, s) = fdt.reg(mem, parent: fdt.root) {
            ramBase = PhysicalAddress(a); ramSize = s
        }
        // Device window: everything below RAM on QEMU; Apple SoCs put MMIO
        // above RAM at 0x2_0000_0000+, handled per-SoC.
        if ramBase.raw > 0 { deviceBase = PhysicalAddress(0); deviceSize = ramBase.raw }

        // A payload can be handed a watchdog too, and then `reboot` works
        // the same way it does when we own the machine.
        watchdog = Watchdog.discover(fdt)
        // And the other console, for the same reason: which cable is on the
        // desk is not something the tree we were given can tell us, so take
        // both when both are described.
        if let (dock, parent) = fdt.node(compatible: "apple,dockchannel-uart"),
           let (base, _) = fdt.reg(dock, parent: parent), base != 0 {
            dockChannelBase = UInt(base)
        }

        if let chosen = fdt.child(fdt.root, named: FDT.buf("chosen")),
           let path = fdt.property(chosen, "stdout-path"),
           let (uart, parent) = fdt.nodeWithParent(atPath: path.string) {
            if let compat = fdt.property(uart, "compatible") {
                if compat.containsString("arm,pl011") { uartKind = .pl011 }
                else if compat.containsString("apple,s5l-uart") { uartKind = .s5l }
            }
            // reg is relative to the parent's ranges; flat on QEMU and in m1n1's DT.
            if let (a, _) = fdt.reg(uart, parent: parent ?? fdt.root) {
                uartBase = UInt(a)
            }
        }
    }

    /// First page above everything the loader left in RAM: the image, and
    /// on iBoot layouts boot_args + device tree + payloads (topOfKernelData),
    /// on FDT layouts the DTB if it sits right after us.
    static var firstFreePageAfterImage: PhysicalAddress {
        var p = imageEnd.alignedUp(to: PageAllocator.pageSize)
        // Appended payloads sit immediately past the image and are part of the
        // file we were loaded from, so they are ours to keep, not free space.
        if payloadEnd > p.raw { p = PhysicalAddress(payloadEnd).alignedUp(to: PageAllocator.pageSize) }
        if let args = bootArgs, args.topOfKernelData > p.raw {
            p = PhysicalAddress(args.topOfKernelData).alignedUp(to: PageAllocator.pageSize)
        }
        if let fdt = dtb {
            let dtbEnd = dtbAddress + UInt64(fdt.totalSize)
            if dtbAddress < p.raw + PageAllocator.pageSize && dtbEnd > p.raw {
                p = PhysicalAddress(dtbEnd).alignedUp(to: PageAllocator.pageSize)
            }
        }
        return p
    }

    /// Every MMIO window arm-io publishes, as (physical base, size). The
    /// first one is not the only one: DARTs and PCIe live in the others.
    static func forEachDeviceWindow(_ body: (PhysicalAddress, UInt64) -> Void) {
        guard let tree = adt, let armio = armIO else {
            body(deviceBase, deviceSize)
            return
        }
        var i = 0
        while let (_, parent, size) = tree.ranges(armio, index: i) {
            if size > 0 { body(PhysicalAddress(parent), size) }
            i += 1
            if i > 64 { break }                 // t8103 has 4, t8142 22
        }
        if i == 0 { body(deviceBase, deviceSize) }
    }

    /// Keep the bring-up watchdog quiet. Only touches the hardware once
    /// something armed it: an emulator may describe a watchdog it does not
    /// implement, and the registers then abort.
    @inline(__always)
    static func petWatchdog() {
        if watchdogTimeout > 0 { watchdog?.pet() }
    }

    static func describe() {
        Console.write("platform  = ")
        switch source {
        case .defaults: Console.writeLine("defaults (no DTB)")
        case .fdt: Console.writeLine("from DTB")
        case .iboot: Console.writeLine("from iBoot boot_args + ADT")
        case .bare:
            Console.write("bare Apple silicon (nothing in x0; ")
            if let soc = bareSoC {
                Console.write(soc.name); Console.writeLine(" addresses, from MIDR)")
            } else {
                Console.write("core not in the table, "); Console.write(AppleSoC.fallback.name)
                Console.writeLine("'s addresses guessed)")
            }
        }
        if let soc = socCompatible {
            Console.write("soc       = "); Console.write(soc.string); Console.putByte(0x0a)
        }
        if let fdt = dtb, let model = fdt.property(fdt.root, "model") {
            Console.write("model     = "); Console.write(model.string); Console.putByte(0x0a)
        }
        if let tree = adt {
            if let model = tree.property(tree.root, "model") ?? tree.property(tree.root, "compatible") {
                Console.write("model     = "); Console.write(model.string); Console.putByte(0x0a)
            }
            if let args = bootArgs {
                Console.write("boot_args = rev "); Console.writeDecimal(UInt64(args.revision))
                Console.write(", virtBase "); Console.writeHex(args.virtBase)
                Console.write(", topOfKernelData "); Console.writeHex(args.topOfKernelData); Console.putByte(0x0a)
                Console.write("cmdline   = "); Console.write(args.commandLine); Console.putByte(0x0a)
            }
            Console.write("mmio      =")
            var windows = 0
            forEachDeviceWindow { base, size in
                if windows > 0 && windows % 3 == 0 { Console.write("\n           ") }
                Console.write(" "); Console.writeHex(base.raw, digits: 10)
                Console.write("+"); Console.writeHex(size, digits: 9)
                windows += 1
            }
            Console.putByte(0x0a)
            if let c = aic {
                Console.write("aic       = "); Console.writeHex(UInt64(c.base))
                Console.write("  "); Console.writeDecimal(UInt64(c.interruptCount))
                Console.write(" interrupts")
                if let irq = uartIRQ { Console.write(", uart on "); Console.writeDecimal(UInt64(irq)) }
                Console.putByte(0x0a)
            }
            if let pm = pmgr {
                Console.write("pmgr      = "); Console.writeDecimal(UInt64(pm.deviceCount))
                Console.writeLine(" power domains")
            }
            if let wdt = watchdog {
                Console.write("wdt       = "); Console.writeHex(UInt64(wdt.base)); Console.writeLine("  (reboot available)")
            }
        }
        Console.write("ram       = "); Console.writeHex(ramBase.raw); Console.write(" + "); Console.writeHex(ramSize); Console.putByte(0x0a)
        Console.write("uart      = "); Console.writeHex(UInt64(uartBase))
        switch uartKind {
        case .pl011: Console.writeLine("  pl011")
        case .s5l: Console.writeLine("  apple s5l")
        case .none: Console.writeLine("  none")
        }
        if let dock = dockChannelBase {
            Console.write("dockchan  = "); Console.writeHex(UInt64(dock))
            Console.writeLine("  apple dockchannel (second console)")
        }
    }
}

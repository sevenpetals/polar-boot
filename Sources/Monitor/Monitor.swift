// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Interactive monitor: `polar-boot> ` prompt over the console. No heap:
// the line buffer and token table live in one page from the allocator.

// Apple IMPL-DEF sysregs the `sysprobe` command reads (Assembly/cpu.S), each
// via ProbedAccess so an UNDEF on this SoC is reported, not fatal.
@_extern(c, "sysreg_ctrr_m4_lwr_el2") func sysreg_ctrr_m4_lwr_el2() -> UInt64
@_extern(c, "sysreg_ctrr_m4_upr_el2") func sysreg_ctrr_m4_upr_el2() -> UInt64
@_extern(c, "sysreg_aic_ipi_sr_el1") func sysreg_aic_ipi_sr_el1() -> UInt64
@_extern(c, "sysreg_s3_5_c15_c1_3") func sysreg_s3_5_c15_c1_3() -> UInt64
@_extern(c, "sysreg_ipi_rr_local_el1") func sysreg_ipi_rr_local_el1() -> UInt64
@_extern(c, "sysreg_ipi_rr_global_el1") func sysreg_ipi_rr_global_el1() -> UInt64

enum Monitor {
    static let version: StaticString = Build.version
    static let lineCapacity = 256
    static let maxTokens = 16

    nonisolated(unsafe) static var line: UnsafeMutablePointer<UInt8>! = nil
    nonisolated(unsafe) static var lineLength = 0
    /// Token table: pairs of (start, length), maxTokens entries.
    nonisolated(unsafe) static var tokens: UnsafeMutablePointer<Int>! = nil
    nonisolated(unsafe) static var tokenCount = 0
    /// Kernel command line override for `boot`, NUL-terminated, in the monitor page.
    nonisolated(unsafe) static var bootargs: UnsafeMutablePointer<UInt8>! = nil
    static let bootargsCapacity = 1024
    /// Whether `boot` powers the USB-C fabric/PHY before it jumps. On by default
    /// (a payload's dwc3/atcphy drivers expect the firmware to have done it), but
    /// the bring-up reads Apple sub-blocks at addresses that are wrong on some
    /// SoCs (t8152 aborts in `ATCPHY.bringUpAll`), so it is a toggle rather than
    /// another positional flag: `usb boot off` then `boot`. State, not a flag.
    nonisolated(unsafe) static var usbOnBoot = true

    /// The line, token and bootargs buffers, allocated once (the loop, or an
    /// `execute` at boot, whichever comes first).
    private static func ensureBuffers() {
        guard line == nil else { return }
        guard let page = PageAllocator.allocate() else {
            Console.writeLine("monitor: no memory")
            CPU.halt()
        }
        line = UnsafeMutablePointer<UInt8>(bitPattern: UInt(page.raw))!
        tokens = UnsafeMutablePointer<Int>(bitPattern: UInt(page.raw + UInt64(lineCapacity)))!
        bootargs = UnsafeMutablePointer<UInt8>(bitPattern: UInt(page.raw + 4096))!
        bootargs[0] = 0
    }

    /// Run one command line through the normal dispatch, as if typed.
    static func execute(_ command: StaticString) {
        ensureBuffers()
        Console.write("polar-boot> "); Console.writeLine(command)
        command.withUTF8Buffer { b in
            lineLength = min(b.count, lineCapacity - 1)
            for i in 0..<lineLength { line[i] = b[i] }
        }
        tokenize()
        if tokenCount > 0 { dispatch() }
    }

    /// `hdmi=1` at boot: the sequence proven on the M6 mini (2026-10-09) —
    /// SMC takeover, PCON + HDMI +5V through `pcIO`, then the DCP pipeline,
    /// the t8152 dptx-phy and the swap. M6 only; elsewhere it does nothing.
    static func lightHDMIAtBoot() {
        guard let soc = AppleSoC.identify(SysReg.midr), AppleSoC.sameString(soc.name, "t8152") else { return }
        Console.writeLine("hdmi: lighting the HDMI port at boot")
        execute("rtkit smc")
        guard smc != nil else { Console.writeLine("hdmi: no SMC, so no PCON power; skipped"); return }
        execute("dcp power on")
        execute("dcp hdmi")
        DisplayHandoff.capture()
    }

    static func run() -> Never {
        ensureBuffers()
        Console.writeLine("")
        Console.writeLine(version)
        Console.writeLine("Type 'help' for commands.")
        while true {
            Console.write("polar-boot> ")
            readLine()
            tokenize()
            if tokenCount > 0 { dispatch() }
        }
    }

    // MARK: - line editing

    private static func readLine() {
        lineLength = 0
        while true {
            Platform.petWatchdog()
            let b = Console.getByte()
            switch b {
            case 0x0d, 0x0a:                       // CR / LF
                Console.putByte(0x0a)
                return
            case 0x7f, 0x08:                       // DEL / BS
                if lineLength > 0 {
                    lineLength -= 1
                    Console.write("\u{8} \u{8}")
                }
            case 0x03:                             // ^C: cancel line
                Console.writeLine("^C")
                lineLength = 0
                return
            case 0x20...0x7e:
                if lineLength < lineCapacity - 1 {
                    line[lineLength] = b
                    lineLength += 1
                    Console.putByte(b)
                }
            default:
                break
            }
        }
    }

    private static func tokenize() {
        tokenCount = 0
        var i = 0
        while i < lineLength && tokenCount < maxTokens {
            while i < lineLength && line[i] == 0x20 { i += 1 }
            if i >= lineLength { break }
            let start = i
            while i < lineLength && line[i] != 0x20 { i += 1 }
            tokens[tokenCount * 2] = start
            tokens[tokenCount * 2 + 1] = i - start
            tokenCount += 1
        }
    }

    private static func token(_ n: Int) -> UnsafeBufferPointer<UInt8> {
        UnsafeBufferPointer(start: line + tokens[n * 2], count: tokens[n * 2 + 1])
    }

    private static func token(_ n: Int, is s: StaticString) -> Bool {
        let t = token(n)
        return s.withUTF8Buffer { u in
            if u.count != t.count { return false }
            for i in 0..<u.count where u[i] != t[i] { return false }
            return true
        }
    }

    private static func number(_ n: Int) -> UInt64? {
        guard n < tokenCount else { return nil }
        return parseNumber(token(n))
    }

    /// `settle=N`: microseconds after each Type-C PHY / dpxbar write.
    private static func settleFlag(_ t: UnsafeBufferPointer<UInt8>) -> UInt64? {
        let p: [UInt8] = Array("settle=".utf8)
        guard t.count > p.count else { return nil }
        for i in 0..<p.count where t[i] != p[i] { return nil }
        return parseNumber(UnsafeBufferPointer(rebasing: t[p.count...]))
    }

    private static func usage(_ s: StaticString) {
        Console.write("usage: "); Console.writeLine(s)
    }

    // MARK: - dispatch

    private static func dispatch() {
        if token(0, is: "help") { cmdHelp() }
        else if token(0, is: "version") { Console.writeLine(version) }
        else if token(0, is: "regs") { cmdRegs() }
        else if token(0, is: "cpu") { cmdCPU() }
        else if token(0, is: "smp") { cmdSMP() }
        else if token(0, is: "sysprobe") { cmdSysProbe() }
        else if token(0, is: "mem") { cmdMem() }
        else if token(0, is: "mmu") { cmdMMU() }
        else if token(0, is: "dart") { cmdDART() }
        else if token(0, is: "sart") { cmdSART() }
        else if token(0, is: "pcie") { cmdPCIe() }
        else if token(0, is: "power") { cmdPower() }
        else if token(0, is: "rtkit") { cmdRTKit() }
        else if token(0, is: "atcphy") { cmdATCPHY() }
        else if token(0, is: "usb") { cmdUSB() }
        else if token(0, is: "smc") { cmdSMC() }
        else if token(0, is: "afk") { cmdAFK() }
        else if token(0, is: "dcp") { cmdDCP() }
        else if token(0, is: "fb") { cmdFramebuffer() }
        else if token(0, is: "irq") { cmdIRQ() }
        else if token(0, is: "timer") { cmdTimer() }
        else if token(0, is: "baud") { cmdBaud() }
        else if token(0, is: "heap") {
            if tokenCount > 1 && token(1, is: "test") { HeapTest.run() } else { Heap.dump() }
        }
        else if token(0, is: "md") { cmdMemoryDump() }
        else if token(0, is: "md32") { cmdMemoryDump32() }
        else if token(0, is: "mdw") { cmdWordDump() }
        else if token(0, is: "mr") { cmdMemoryRead(width: 8) }
        else if token(0, is: "mr.w") { cmdMemoryRead(width: 4) }
        else if token(0, is: "mr.b") { cmdMemoryRead(width: 1) }
        else if token(0, is: "mw") { cmdMemoryWrite(width: 8) }
        else if token(0, is: "mw.w") { cmdMemoryWrite(width: 4) }
        else if token(0, is: "mw.b") { cmdMemoryWrite(width: 1) }
        else if token(0, is: "map") { cmdMap() }
        else if token(0, is: "unmap") { cmdUnmap() }
        else if token(0, is: "walk") || token(0, is: "pte") { cmdWalk() }
        else if token(0, is: "v2p") || token(0, is: "virt2phys") { cmdV2P() }
        else if token(0, is: "el1") { if requireEL2() { cmdEL1() } }
        else if token(0, is: "vm") { if requireEL2() { Hypervisor.runDemoVM() } }
        else if token(0, is: "trace") { cmdTrace() }
        else if token(0, is: "brk") { CPU.brk(); Console.writeLine("back from brk") }
        else if token(0, is: "reboot") { cmdReboot() }
        else if token(0, is: "wdt") { cmdWatchdog() }
        else if token(0, is: "boot") { cmdBoot() }
        else if token(0, is: "chainload") { cmdChainload() }
        else if token(0, is: "payloads") { cmdPayloads() }
        else if token(0, is: "fdt") { cmdFDT() }
        else if token(0, is: "bootargs") { cmdBootargs() }
        else if token(0, is: "load") { cmdLoad() }
        else if token(0, is: "save") { cmdSave() }
        else if token(0, is: "adt") { cmdADT() }
        else {
            Console.write("unknown command: "); Console.write(token(0)); Console.writeLine("  (try 'help')")
        }
    }

    private static func cmdHelp() {
        Console.writeLine("commands:")
        Console.writeLine("  help                      this text")
        Console.writeLine("  version                   build identification")
        Console.writeLine("  regs                      system registers of the current EL")
        Console.writeLine("  cpu                       CPU identification")
        Console.writeLine("  smp [<idx> [cpustart-base]]   list /cpus, or start a secondary")
        Console.writeLine("                            core and read its MIDR_EL1 (E/M clusters)")
        Console.writeLine("  sysprobe                  read Apple IMPL-DEF sysregs (CTRR, IPI),")
        Console.writeLine("                            reporting UNDEF safely — is FreeBSD's CTRR read ok")
        Console.writeLine("  mem                       memory map + page allocator")
        Console.writeLine("  mmu                       MMU state")
        Console.writeLine("  heap [test]               heap statistics / bare-metal allocator exercise")
        Console.writeLine("  power [<device>]          power domains from the device tree")
        Console.writeLine("  rtkit <node> [timeout-ms] bring up a coprocessor over its mailbox")
        Console.writeLine("  atcphy <port>             wake the ATC USB-C PHY (t8142), port 0 or 1")
        Console.writeLine("  usb [probe|host|device|watch <port> [secs]]   USB-C ports: registers, the")
        Console.writeLine("                            xHCI protocol map, the tree's host recipe, or a")
        Console.writeLine("                            change watcher for plugging a cable in")
        Console.writeLine("  usb vbus | usb pd [...]   the PD controllers: the factory VBUS recipe, or")
        Console.writeLine("                            Apple's `ace` read/write/4cc/dfp by hand")
        Console.writeLine("  usb tunable [<name> <addr>]   the tunable window table, or apply one by hand")
        Console.writeLine("  usb power                 power the USB fabric only, then read every port")
        Console.writeLine("  usb boot [on|off]         power the USB fabric/PHY before boot (off for t8152)")
        Console.writeLine("  usb gadget [start [<port>]|stop]   this console as a USB serial port (CDC-ACM,")
        Console.writeLine("                            1209:0001); `load`/`chainload` then work over USB")
        Console.writeLine("  smc [<key>|keys]          read a system management controller key")
        Console.writeLine("  smc write <key> <hex>     write one, e.g. smc write pcIO 0100800000000f00")
        Console.writeLine("  afk <endpoint> [count]    bring up an endpoint's rings and read messages")
        Console.writeLine("  dcp [up|power on|off|link|start|call <method>|quiet|verbose]   display")
        Console.writeLine("  dcp dp [pd|power|phy] [2|4] [rbr|hbr|hbr2|hbr3]   light a USB-C DP monitor (M6)")
        Console.writeLine("  dcp dp iboot <2|4>         light via the DCP iBoot protocol (firmware PHY)")
        Console.writeLine("  dcp dpcd <2|4> <addr> [n]  read the DP sink's DPCD through its DCPEXT")
        Console.writeLine("                            coprocessor: HDMI power (SMC pcIO, needs `rtkit smc`),")
        Console.writeLine("                            take over, IOMFB link (ep 0x37), start_signal")
        Console.writeLine("  dart [<name> [iova]]      list DARTs, or dump one\'s streams and mappings")
        Console.writeLine("  dart <name> map <stream> <iova> <pa> [pages]   program an IOVA mapping")
        Console.writeLine("  sart [<name>]             the SART's 16 allowed ranges (read-only)")
        Console.writeLine("  pcie [init]               the PCIe root complex; init runs m1n1's pcie_init")
        Console.writeLine("  irq [uart on|off|test]    interrupt controller, counters, console receive IRQ")
        Console.writeLine("                            (uart on is experimental: polling stays as the fallback)")
        Console.writeLine("  timer <hz> | timer off    periodic timer interrupt")
        Console.writeLine("  baud <rate>               set the s5l console line rate (e.g. 1500000);")
        Console.writeLine("                            switch your terminal to match after")
        Console.writeLine("  md <addr> [bytes]         hex dump (default 64 bytes, byte reads)")
        Console.writeLine("  mdw <addr> [words]        32-bit dump — use this for device registers")
        Console.writeLine("  mr[.w|.b] <addr>          read a word, 64-bit by default")
        Console.writeLine("  mw <addr> <value>         write 64-bit word (mw.w 32-bit, mw.b 8-bit)")
        Console.writeLine("  map <va> <pa> <size> [rw|rwx|ro|dev]   stage-1 map")
        Console.writeLine("  unmap <va> <size>")
        Console.writeLine("  walk <va> | pte <va>      dump page table walk")
        Console.writeLine("  v2p <va>                  software translate")
        Console.writeLine("  brk                       trigger a breakpoint exception")
        Console.writeLine("  el1 [arg]                 run the EL1 demo payload (HVC ping/putByte/exit)")
        Console.writeLine("  vm                        run the stage-2 demo VM (guest RAM + traced MMIO)")
        Console.writeLine("  trace [demo|dump|clear]   demo VM tracing MMIO; dump/clear the trace ring")
        Console.writeLine("  boot <image> [dtb] [initrd <addr> <size>] [keepwdt] [asis] [nopcie]   boot an AArch64")
        Console.writeLine("                            Linux Image in RAM (default DTB: ours; keepwdt leaves")
        Console.writeLine("                            the watchdog armed for a payload that pets it; asis")
        Console.writeLine("                            hands the tree over with no edits of ours; nopcie")
        Console.writeLine("                            skips the PCIe bring-up m1n1 does before a kernel)")
        Console.writeLine("  bootargs [text|clear]     kernel command line for boot (written to /chosen/bootargs)")
        Console.writeLine("  payloads [<addr>|boot]    what is appended to the image, m1n1's format;")
        Console.writeLine("                            boot runs it, which is what startup already tried")
        Console.writeLine("  chainload <image> [entry <off>] [nowdt]   hand the machine to another")
        Console.writeLine("                            bare-metal image with our boot_args, m1n1-style — not a")
        Console.writeLine("                            device tree, which would send a peer down the QEMU path")
        Console.writeLine("  fdt [addr] [prepare] [path]   dump a device tree node (ours, /chosen, by default);")
        Console.writeLine("                            prepare first runs the edits boot would make")
        Console.writeLine("  load <addr> <size> [crc]  receive raw bytes over the console (Tools/serial_upload.py)")
        Console.writeLine("  save <addr> <size>        send raw bytes back (Tools/serial_download.py)")
        Console.writeLine("  adt                       where Apple's device tree is, for save")
        Console.writeLine("  reboot                    reset the machine (Apple watchdog, or PSCI at EL1)")
        Console.writeLine("  wdt <seconds>|off         bring-up watchdog: reboot if nothing happens")
    }

    private static func reg(_ name: StaticString, _ v: UInt64) {
        Console.write("  "); Console.write(name); Console.write(" = "); Console.writeHex(v); Console.putByte(0x0a)
    }

    private static func cmdRegs() {
        Console.write("EL"); Console.writeDecimal(CPU.currentEL.rawValue); Console.writeLine(":")
        if CPU.currentEL == .el2 {
            reg("SCTLR_EL2", SysReg.sctlrEL2)
            reg("HCR_EL2  ", SysReg.hcrEL2)
            reg("TCR_EL2  ", SysReg.tcrEL2)
            reg("TTBR0_EL2", SysReg.ttbr0EL2)
            reg("MAIR_EL2 ", SysReg.mairEL2)
            reg("VBAR_EL2 ", SysReg.vbarEL2)
            reg("VTCR_EL2 ", SysReg.vtcrEL2)
            reg("VTTBR_EL2", SysReg.vttbrEL2)
            reg("CPTR_EL2 ", SysReg.cptrEL2)
            reg("TTBR1_EL2", SysReg.ttbr1EL2)
        } else {
            reg("SCTLR_EL1", SysReg.sctlrEL1)
            reg("TCR_EL1  ", SysReg.tcrEL1)
            reg("TTBR0_EL1", SysReg.ttbr0EL1)
            reg("TTBR1_EL1", SysReg.ttbr1EL1)
            reg("MAIR_EL1 ", SysReg.mairEL1)
            reg("VBAR_EL1 ", SysReg.vbarEL1)
            reg("CPACR_EL1", SysReg.cpacrEL1)
        }
        reg("ESR      ", SysReg.esr)
        reg("FAR      ", SysReg.far)
        reg("ELR      ", SysReg.elr)
        reg("SPSR     ", SysReg.spsr)
        reg("DAIF     ", SysReg.daif)
        reg("SP       ", SysReg.sp)
    }

    private static func cmdCPU() {
        reg("MIDR_EL1 ", SysReg.midr)
        reg("MPIDR_EL1", SysReg.mpidr)
        reg("MMFR0    ", SysReg.idAA64MMFR0)
        reg("MMFR1    ", SysReg.idAA64MMFR1)
        reg("PFR0     ", SysReg.idAA64PFR0)
        Console.write("  CNTFRQ    = "); Console.writeDecimal(SysReg.cntfrq); Console.writeLine(" Hz")
        Console.write("  CNTPCT    = "); Console.writeDecimal(SysReg.cntpct); Console.putByte(0x0a)
        Console.write("  PARange   = "); Console.writeDecimal(MMU.paRangeBits); Console.writeLine(" bits")
    }

    /// List `/cpus`, or start one secondary core and read its MIDR_EL1 — the
    /// only way to read the E and M cluster part numbers. The
    /// cpustart base is a guess for t8152 (m1n1 has no offset for it), so it is
    /// overridable; run `wdt 60` first, since a wrong write hangs.
    private static func cmdSMP() {
        guard let adt = Platform.adt, let armIO = Platform.armIO else {
            Console.writeLine("smp: no device tree"); return
        }
        if tokenCount == 1 {
            Console.writeLine("  idx  reg        cluster core die  state")
            SMP.forEach(adt) { i, t in
                Console.write("  "); Console.writeDecimal(UInt64(i))
                Console.write("    "); Console.writeHex(UInt64(t.reg), digits: 8)
                Console.write("   cl "); Console.writeDecimal(UInt64(t.cluster))
                Console.write(" co "); Console.writeDecimal(UInt64(t.core))
                Console.write(" die "); Console.writeDecimal(UInt64(t.die))
                Console.writeLine(t.running ? "  running (boot)" : "  stopped")
                return true
            }
            if let base = SMP.defaultStartBase(adt, armIO: armIO) {
                Console.write("  `smp <idx> [cpustart-base]`; default base = ")
                Console.writeHex(base, digits: 10); Console.putByte(0x0a)
            }
            return
        }
        guard let idx = number(1) else { usage("smp <index> [cpustart-base]"); return }
        let base = number(2) ?? SMP.defaultStartBase(adt, armIO: armIO) ?? 0
        if base == 0 { Console.writeLine("smp: no cpustart base known; pass one"); return }
        Console.write("  starting cpu "); Console.writeDecimal(idx)
        Console.write(", cpustart-base "); Console.writeHex(base, digits: 10); Console.putByte(0x0a)
        if let midr = SMP.startAndReadMIDR(adt, index: Int(idx), cpuStartBase: base) {
            Console.write("  MIDR_EL1 = "); Console.writeHex(midr, digits: 16)
            Console.write("  part "); Console.writeHex((midr >> 4) & 0xfff, digits: 3)
            Console.putByte(0x0a)
        } else {
            Console.writeLine("  no response (timeout / wrong base / RVBAR locked / already running)")
        }
    }

    /// Read Apple IMPL-DEF sysregs FreeBSD touches, reporting UNDEF instead of
    /// halting (ProbedAccess catches the trapped/undefined MRS). The headline is
    /// CTRR: FreeBSD reads CTRR_M4_LWR/UPR unconditionally for a core part >=
    /// 0x52 and dies before console if they UNDEF on H18 (t8152 part 0x073).
    private static func cmdSysProbe() {
        func probe(_ name: StaticString, _ read: () -> UInt64) {
            var v: UInt64 = 0
            let ok = ProbedAccess.attempt { v = read() }
            Console.write("  "); Console.write(name)
            var pad = 26 - name.utf8CodeUnitCount
            while pad > 0 { Console.putByte(UInt8(ascii: " ")); pad -= 1 }
            if ok { Console.write("= "); Console.writeHex(v) }
            else { Console.write("UNDEF / trapped") }
            Console.putByte(0x0a)
        }
        Console.writeLine("Apple IMPL-DEF sysregs at EL2 (UNDEF = not implemented on this core):")
        probe("CTRR_M4_LWR S3_0_C11_C1_0") { sysreg_ctrr_m4_lwr_el2() }
        probe("CTRR_M4_UPR S3_0_C11_C1_1") { sysreg_ctrr_m4_upr_el2() }
        probe("AIC_IPI_SR  S3_5_C15_C1_1") { sysreg_aic_ipi_sr_el1() }
        probe("VMTMR_FIQ   S3_5_C15_C1_3") { sysreg_s3_5_c15_c1_3() }
        probe("IPI_RR_LOC  S3_5_C15_C0_0") { sysreg_ipi_rr_local_el1() }
        probe("IPI_RR_GLB  S3_5_C15_C0_1") { sysreg_ipi_rr_global_el1() }
    }

    private static func cmdMem() {
        Console.write("  device    "); Console.writeHex(Platform.deviceBase.raw)
        Console.write(" + "); Console.writeHex(Platform.deviceSize); Console.putByte(0x0a)
        Console.write("  ram       "); Console.writeHex(Platform.ramBase.raw)
        Console.write(" + "); Console.writeHex(Platform.ramSize); Console.putByte(0x0a)
        Console.write("  image     "); Console.writeHex(Platform.imageStart.raw)
        Console.write(" .. "); Console.writeHex(Platform.imageEnd.raw); Console.putByte(0x0a)
        Console.write("  allocator "); Console.writeHex(PageAllocator.regionBase.raw)
        Console.write("  "); Console.writeDecimal(PageAllocator.freePages)
        Console.write(" free / "); Console.writeDecimal(PageAllocator.pageCount); Console.writeLine(" pages")
    }

    private static func cmdMMU() {
        Console.writeLine(MMU.isEnabled ? "MMU: enabled (16 KB granule, 48-bit VA)" : "MMU: disabled")
        MMU.dumpState()
    }

    /// `md32 <addr> [bytes]`: aligned 32-bit volatile reads, four per line,
    /// in FreeBSD apple_regdump's format so two dumps diff line by line. For
    /// MMIO, where a byte load can SError; the block must be powered.
    private static func cmdMemoryDump32() {
        guard let addr = number(1), addr & 3 == 0 else { usage("md32 <addr, 4-aligned> [bytes]"); return }
        let count = (number(2) ?? 64) & ~3
        var off: UInt64 = 0
        while off < count {
            if off == 0 { Console.write("000000:") } else { Console.writeHex(off, digits: 4); Console.write(":") }
            var i: UInt64 = 0
            while i < 16 && off + i < count {
                let v = TypeCDP.read32(addr + off + i)
                Console.write(" "); Console.writeHex(UInt64(v), digits: 8, prefix: false)
                i += 4
            }
            Console.putByte(0x0a)
            off += 16
        }
    }

    private static func cmdMemoryDump() {
        guard let addr = number(1) else { usage("md <addr> [bytes]"); return }
        let count = number(2) ?? 64
        let p = UnsafePointer<UInt8>(bitPattern: UInt(addr))!
        var off: UInt64 = 0
        while off < count {
            Console.writeHex(addr + off); Console.write(": ")
            var i: UInt64 = 0
            while i < 16 {
                if off + i < count {
                    let b = p[Int(off + i)]
                    Console.writeHex(UInt64(b), digits: 2, prefix: false)
                } else { Console.write("  ") }
                Console.write(i == 7 ? "  " : " ")
                i += 1
            }
            Console.write(" |")
            i = 0
            while i < 16 && off + i < count {
                let b = p[Int(off + i)]
                Console.putByte(b >= 0x20 && b < 0x7f ? b : UInt8(ascii: "."))
                i += 1
            }
            Console.writeLine("|")
            off += 16
        }
    }

    /// Registers that only answer 32-bit accesses hang the machine when read
    /// a byte at a time, so device memory wants this rather than `md`.
    private static func cmdWordDump() {
        guard let addr = number(1) else { usage("mdw <addr> [words]"); return }
        let count = number(2) ?? 8
        var i: UInt64 = 0
        while i < count {
            if i % 4 == 0 {
                if i > 0 { Console.putByte(0x0a) }
                Console.writeHex(addr + i * 4); Console.write(":")
            }
            let p = UnsafePointer<UInt32>(bitPattern: UInt(addr + i * 4))!
            Console.write(" "); Console.writeHex(UInt64(p.pointee), digits: 8)
            i += 1
        }
        Console.putByte(0x0a)
    }

    /// The width matters on device memory: most blocks answer a 32-bit read of
    /// a 32-bit register and fault or return nonsense for a 64-bit one, which
    /// reaches two registers at once. `mr` stays 64-bit for RAM.
    private static func cmdMemoryRead(width: Int) {
        guard let addr = number(1) else { usage("mr[.w|.b] <addr>"); return }
        let value: UInt64
        switch width {
        case 1: value = UInt64(UnsafePointer<UInt8>(bitPattern: UInt(addr))!.pointee)
        case 4: value = UInt64(UnsafePointer<UInt32>(bitPattern: UInt(addr))!.pointee)
        default: value = UnsafePointer<UInt64>(bitPattern: UInt(addr))!.pointee
        }
        Console.writeHex(addr); Console.write(": ")
        Console.writeHex(value, digits: width * 2); Console.putByte(0x0a)
    }

    private static func cmdMemoryWrite(width: Int) {
        guard let addr = number(1), let value = number(2) else { usage("mw[.w|.b] <addr> <value>"); return }
        switch width {
        case 1: UnsafeMutablePointer<UInt8>(bitPattern: UInt(addr))!.pointee = UInt8(truncatingIfNeeded: value)
        case 4: UnsafeMutablePointer<UInt32>(bitPattern: UInt(addr))!.pointee = UInt32(truncatingIfNeeded: value)
        default: UnsafeMutablePointer<UInt64>(bitPattern: UInt(addr))!.pointee = value
        }
        Console.writeHex(addr); Console.write(" <- "); Console.writeHex(value, digits: width * 2); Console.putByte(0x0a)
    }

    private static func cmdMap() {
        guard let va = number(1), let pa = number(2), let size = number(3) else {
            usage("map <va> <pa> <size> [rw|rwx|ro|dev]"); return
        }
        var attrs = MemoryAttributes.normalRW
        if tokenCount > 4 {
            if token(4, is: "rwx") { attrs = .normalRWX }
            else if token(4, is: "ro") { attrs = .normalRO }
            else if token(4, is: "dev") { attrs = .device }
            else if !token(4, is: "rw") { usage("map <va> <pa> <size> [rw|rwx|ro|dev]"); return }
        }
        let g = Granule16K.pageSize
        if va % g != 0 || pa % g != 0 || size % g != 0 || size == 0 {
            Console.writeLine("map: va/pa/size must be 16 KB multiples"); return
        }
        guard let table = MMU.kernelTable else { Console.writeLine("map: MMU not set up"); return }
        let ok = table.map(VirtualAddress(va), to: PhysicalAddress(pa), size: size, attrs)
        CPU.TLB.invalidateCurrentEL()
        Console.writeLine(ok ? "mapped" : "map: out of pages")
    }

    private static func cmdUnmap() {
        guard let va = number(1), let size = number(2) else { usage("unmap <va> <size>"); return }
        guard let table = MMU.kernelTable else { Console.writeLine("unmap: MMU not set up"); return }
        table.unmap(VirtualAddress(va), size: size)
        CPU.TLB.invalidateCurrentEL()
        Console.writeLine("unmapped")
    }

    private static func cmdTrace() {
        if tokenCount > 1, token(1, is: "dump") { MMIOTraceLog.dump(); return }
        if tokenCount > 1, token(1, is: "clear") { MMIOTraceLog.reset(); Console.writeLine("trace: cleared"); return }
        // Default (or `trace demo`): run the demo VM, logging every access; the
        // ring is also filled, so `trace dump` reprints it afterwards.
        if requireEL2() { Hypervisor.runDemoVM(verbose: true) }
    }

    private static func requireEL2() -> Bool {
        if CPU.currentEL != .el2 {
            Console.writeLine("this command needs EL2 (we are running at EL1)")
            return false
        }
        // VHE (E2H=1) is now supported: configureEL1 programs the guest through
        // the _EL12 encodings and runAtEL1 drops HCR_EL2.TGE for the guest run.
        return true
    }

    private static func cmdEL1() {
        let arg = number(1) ?? 0x7
        Console.writeLine("EL2: entering EL1")
        if let code = Hypervisor.runAtEL1(entry: cpu_function_address_el1_demo(), arg: arg) {
            Console.write("EL2: back in monitor, exit code "); Console.writeHex(code, digits: 4)
            Console.write(", hypercalls so far "); Console.writeDecimal(Hypervisor.hvcCount); Console.putByte(0x0a)
        } else {
            Console.writeLine("el1: out of pages for the EL1 stack")
        }
    }

    private static func cmdLoad() {
        guard let addr = number(1), let size = number(2) else { usage("load <addr> <size> [crc32]"); return }
        var crc: UInt32? = nil
        if tokenCount > 3 {
            guard let c = number(3), c <= UInt64(UInt32.max) else { usage("load <addr> <size> [crc32]"); return }
            crc = UInt32(c)
        }
        SerialLoad.receive(to: addr, size: size, expectedCRC: crc)
    }

    private static var bootargsLength: Int {
        var n = 0
        while n < bootargsCapacity && bootargs[n] != 0 { n += 1 }
        return n
    }

    /// The coprocessors we have brought up, so a second command can talk to
    /// them without repeating the handshake.
    nonisolated(unsafe) static var smc: SMC? = nil
    /// The last coprocessor `rtkit` brought up, so `afk` can use it.
    nonisolated(unsafe) static var coprocessor: RTKit? = nil

    private static func cmdRTKit() {
        guard let adt = Platform.adt, let armIO = Platform.armIO else {
            Console.writeLine("rtkit: no Apple device tree"); return
        }
        guard tokenCount > 1 else { usage("rtkit <node> [timeout-ms]   (e.g. smc)"); return }
        let timeout = number(2) ?? 1000
        guard let node = adt.child(armIO, named: token(1)) else {
            Console.write("rtkit: no /arm-io/"); Console.write(token(1)); Console.putByte(0x0a); return
        }
        if let pm = Platform.pmgr, pm.isPowered(adt, node) == false {
            Console.writeLine("rtkit: that block is powered down; its registers would hang the machine")
            return
        }
        guard let asc = ASC.discover(adt, armIO: armIO, node: node) else {
            Console.writeLine("rtkit: no mailbox register in the device tree"); return
        }
        asc.describe()
        // SMC keeps its buffers in its own SRAM; anything else would need a
        // DART, which this does not set up yet.
        let isSMC = token(1, is: "smc")
        let rtkit = RTKit(asc: asc, name: isSMC ? "smc" : "rtkit", usesDeviceMemory: isSMC)

        // A coprocessor behind an IOMMU names it by phandle; what it points
        // at is a mapper node whose `reg` is the stream and whose parent is
        // the DART itself.
        if !isSMC, let iommu = adt.property(node, "iommu-parent"), let phandle = iommu.u32,
           let (mapper, owner) = adt.nodeAndParent(withPhandle: phandle), let dartNode = owner {
            let stream = Int(adt.property(mapper, "reg")?.u32 ?? 0)
            if let pm = Platform.pmgr, pm.isPowered(adt, dartNode) == false {
                Console.writeLine("rtkit: that block's IOMMU is powered down"); return
            }
            if let dart = DART.from(adt, armIO: armIO, node: dartNode) {
                rtkit.dart = dart
                rtkit.dartStream = stream
                // The IOMMU has its own per-machine tweaks; a coprocessor
                // fetching through an unconfigured one gets nowhere.
                if !asc.isRunning, let t = adt.property(dartNode, "dart-tunables-instance-0") {
                    let n = Tunables.apply(t, base: UInt64(dart.base))
                    Console.write("  applied "); Console.writeDecimal(UInt64(n))
                    Console.writeLine(" iommu tunables")
                }
                // The low part of a coprocessor's address space belongs to
                // its firmware — dart-dcp already has pages mapped from zero
                // upward — so allocate well clear of it. m1n1 uses the same
                // 256 MB offset from the device tree's vm-base.
                // vm-base is 64-bit on t8110/gen3 trees (2^40 does not fit 32);
                // read it width-aware or a gen3 DART's base truncates to 0.
                let vmProp = adt.property(dartNode, "vm-base")
                let vmBase = (vmProp?.length == 8 ? vmProp?.u64 : vmProp?.u32.map { UInt64($0) }) ?? 0
                rtkit.nextDeviceAddress = vmBase &+ 0x1000_0000
                Console.write("  iommu at "); Console.writeHex(UInt64(dart.base), digits: 10)
                Console.write(", stream "); Console.writeDecimal(UInt64(stream))
                Console.write(", addresses from "); Console.writeHex(rtkit.nextDeviceAddress, digits: 8)
                Console.putByte(0x0a)
            }
        }
        // The mailbox node's child carries the mask the coprocessor expects
        // in every address we hand it, and the firmware segment table.
        var nub: ADT.Node? = nil
        adt.forEachChild(node) { child in
            nub = child
            if let mask = adt.property(child, "asc-dram-mask"), let v = mask.u64 {
                rtkit.deviceAddressBase = v
            }
            return false
        }
        rtkit.dart?.clearError()
        // A coprocessor whose CPU has never run cannot fetch its firmware
        // until we map what the boot loader left in memory.
        if !asc.isRunning, let n = nub, rtkit.dart != nil {
            let mapped = rtkit.mapFirmware(adt, nub: n)
            if mapped > 0 {
                Console.write("  mapped "); Console.writeDecimal(UInt64(mapped))
                Console.writeLine(" firmware segments")
            }
        }
        // A stopped coprocessor also wants its register tweaks applied
        // before it runs; some will not start without them.
        if !asc.isRunning, let tunables = adt.property(node, "asio-ascwrap-tunables") {
            let n = Tunables.apply(tunables, base: UInt64(asc.cpuBase), verbose: true)
            Console.write("  applied "); Console.writeDecimal(UInt64(n)); Console.writeLine(" tunables")
        }
        guard rtkit.boot(timeoutMilliseconds: timeout) else {
            Console.writeLine("rtkit: handshake failed")
            asc.describe()
            if let dart = rtkit.dart {
                let e = dart.error
                Console.write("  iommu error "); Console.writeHex(UInt64(e.raw), digits: 8)
                Console.write(" at "); Console.writeHex(e.address, digits: 10)
                if e.raw & (1 << 31) != 0 {
                    Console.write("  stream "); Console.writeDecimal(UInt64((e.raw >> 24) & 0xf))
                    if e.raw & 1 != 0 { Console.write("  no-ttbr") }
                    if e.raw & 2 != 0 { Console.write("  no-l2") }
                    if e.raw & 4 != 0 { Console.write("  no-pte") }
                    if e.raw & 8 != 0 { Console.write("  write-fault") }
                    if e.raw & 0x10 != 0 { Console.write("  read-fault") }
                }
                Console.putByte(0x0a)
            }
            return
        }
        Console.writeLine("rtkit: booted")
        coprocessor = rtkit
        rtkit.describe()
        if isSMC {
            let client = SMC(rtkit: rtkit)
            if client.start() {
                Console.write("  smc shared memory at "); Console.writeHex(client.sharedMemory, digits: 10)
                Console.putByte(0x0a)
                // A write stores to that address, so it had better be the
                // SMC's SRAM: on t8152 the nub names the window
                // (region-base/size, 0x30de00000 + 0x120000).
                if let n = nub, let base = adt.property(n, "region-base")?.u64,
                   let size = adt.property(n, "region-size")?.u64,
                   client.sharedMemory < base || client.sharedMemory + 0x4000 > base + size {
                    Console.writeLine("  smc: that is outside the nub's region; writes refused")
                    client.writesAllowed = false
                }
                smc = client
            } else {
                Console.writeLine("  smc: endpoint did not start")
            }
        }
    }

    private static func cmdATCPHY() {
        guard Platform.adt != nil, Platform.armIO != nil else {
            Console.writeLine("atcphy: no Apple device tree"); return
        }
        let port = Int(number(1) ?? 0)
        Console.write("atcphy: bringing up port "); Console.writeDecimal(UInt64(port)); Console.putByte(0x0a)
        if ATCPHY.bringUp(port: port, verbose: true) {
            Console.writeLine("atcphy: PHY up")
        } else {
            Console.writeLine("atcphy: bring-up failed (see the stage that stopped above)")
        }
    }

    private static func cmdUSB() {
        // The pre-jump bring-up toggle is pure monitor state — answer it before
        // the tree check so it works on QEMU too.
        if tokenCount > 1, token(1, is: "boot") {
            if tokenCount > 2, token(2, is: "on") { usbOnBoot = true }
            else if tokenCount > 2, token(2, is: "off") { usbOnBoot = false }
            else if tokenCount > 2 { usage("usb boot [on|off]"); return }
            Console.write("usb boot: ")
            Console.writeLine(usbOnBoot ? "on (fabric + ATC PHY + USB2 PHY powered before jump)"
                                        : "off (USB left as the firmware set it)")
            return
        }
        guard Platform.adt != nil, Platform.armIO != nil else {
            Console.writeLine("usb: no Apple device tree"); return
        }
        if tokenCount > 1, token(1, is: "gadget") { cmdUSBGadget(); return }
        let ports = USB.ports()
        if ports.isEmpty { Console.writeLine("usb: no usb-drd/atc-phy pairs in the tree"); return }
        func port(_ n: Int) -> USB.Port? {
            let want = Int(number(n) ?? 0)
            guard let p = ports.first(where: { $0.index == want }) else {
                Console.writeLine("usb: no such port"); return nil
            }
            return p
        }
        if tokenCount > 1, token(1, is: "power") {
            // Power only, then read: what iBoot left in the PHY, before any write.
            Console.write("usb power: "); Console.writeDecimal(UInt64(USB.powerFabric()))
            Console.writeLine(" domain(s)")
            for p in USB.ports() { USB.status(p) }
            return
        }
        if tokenCount > 1, token(1, is: "vbus") {
            let n = USBPD.enableVBUS()
            Console.write("usb vbus: "); Console.writeDecimal(UInt64(n)); Console.writeLine(" PD controller(s) done")
            return
        }
        if tokenCount > 1, token(1, is: "probe") {
            guard let p = port(2) ?? ports.first else { return }
            USB.protocols(p)
            USB.status(p)
            return
        }
        if tokenCount > 1, token(1, is: "watch") {
            guard let p = port(2) else { return }
            _ = USB.watch(p, seconds: number(3) ?? 30)
            return
        }
        if tokenCount > 1, token(1, is: "host") {
            guard let p = port(2) else { return }
            _ = USB.hostMode(p, seconds: number(3) ?? 5)
            USB.status(p)
            return
        }
        if tokenCount > 1, token(1, is: "device") {
            guard let p = port(2) else { return }
            _ = USB.bringUp(p, host: false, verbose: true)
            USB.status(p)
            return
        }
        if tokenCount > 1, token(1, is: "pd") { cmdUSBPD(); return }
        if tokenCount > 1, token(1, is: "tunable") { cmdUSBTunable(ports); return }
        for p in ports { USB.status(p) }
    }

    /// `usb gadget` status, `usb gadget start [n]` (usb-drd<n>, default 0 —
    /// connector 1, where m1n1's own gadget runs), `usb gadget stop`.
    private static func cmdUSBGadget() {
        if tokenCount == 2 { USBGadget.describe(); return }
        if token(2, is: "stop") { USBGadget.stop(); return }
        if token(2, is: "start") {
            _ = USBGadget.start(portIndex: Int(number(3) ?? 0))
            return
        }
        usage("usb gadget [start [<port>] | stop]")
    }

    /// `usb pd` — the console's equivalent of Apple's factory `ace` tool:
    /// `usb pd`, `usb pd <conn> reg <n> [bytes…]`, `usb pd <conn> cmd <4CC> [bytes…]`,
    /// `usb pd <conn> dfp`.
    private static func cmdUSBPD() {
        if tokenCount == 2 { USBPD.dump(); return }
        guard let connector = number(2) else {
            usage("usb pd [<connector> reg <n> [byte…] | cmd <4CC> [byte…] | dfp]"); return
        }
        let conn = UInt32(truncatingIfNeeded: connector)
        if tokenCount == 3 {
            if let st = USBPD.status(connector: conn) {
                Console.write("  status "); Console.writeHex(UInt64(st), digits: 8); Console.putByte(0x0a)
            } else {
                Console.writeLine("  no controller for that connector")
            }
            return
        }
        if token(3, is: "dfp") {
            _ = USBPD.swapToDFP(connector: conn)
            return
        }
        if token(3, is: "reg") {
            guard let reg = number(4) else { usage("usb pd <connector> reg <n> [byte…]"); return }
            let r = UInt8(truncatingIfNeeded: reg)
            if tokenCount == 5 { _ = USBPD.showRegister(connector: conn, reg: r); return }
            var bytes = (UInt64(0), UInt64(0))          // up to 16, m1n1's SPMI limit
            let count = min(tokenCount - 5, 16)
            let ok = withUnsafeMutableBytes(of: &bytes) { raw -> Bool in
                let b = raw.bindMemory(to: UInt8.self)
                for i in 0..<count {
                    guard let v = number(5 + i) else { return false }
                    b[i] = UInt8(truncatingIfNeeded: v)
                }
                return USBPD.writeRegister(connector: conn, reg: r,
                                           UnsafeBufferPointer(start: b.baseAddress, count: count))
            }
            Console.writeLine(ok ? "  written" : "  write failed")
            return
        }
        if token(3, is: "cmd") {
            let name = token(4)
            guard name.count == 4 else { usage("usb pd <connector> cmd <4CC> [byte…]"); return }
            var bytes = (UInt64(0), UInt64(0))
            let count = min(tokenCount - 5, 16)
            let ok = withUnsafeMutableBytes(of: &bytes) { raw -> Bool in
                let b = raw.bindMemory(to: UInt8.self)
                for i in 0..<count {
                    guard let v = number(5 + i) else { return false }
                    b[i] = UInt8(truncatingIfNeeded: v)
                }
                return USBPD.send(connector: conn, fourCC: name,
                                  data: UnsafeBufferPointer(start: b.baseAddress, count: count))
            }
            Console.writeLine(ok ? "  accepted" : "  not accepted")
            return
        }
        usage("usb pd [<connector> reg <n> [byte…] | cmd <4CC> [byte…] | dfp]")
    }

    /// `usb tunable [<name> <address>]` — with no arguments, the table and
    /// which entries have no established window; with them, apply one named
    /// tunable at a window you name yourself. The nine unresolved ones are the
    /// reason this exists: their address would otherwise be a guess written
    /// into someone else's block.
    private static func cmdUSBTunable(_ ports: [USB.Port]) {
        guard let adt = Platform.adt else { return }
        if tokenCount == 2 {
            let counts = USBTunables.counts()
            Console.write("  "); Console.writeDecimal(UInt64(counts.total))
            Console.write(" tunables, "); Console.writeDecimal(UInt64(counts.usb2))
            Console.write(" in the USB2 path, "); Console.writeDecimal(UInt64(counts.unresolved))
            Console.writeLine(" with no established window:")
            USBTunables.forEach { e in
                guard e.window == .unresolved else { return true }
                Console.write("    "); Console.write(e.name)
                Console.write(e.owner == .phy ? "  (atc-phy" : "  (usb-drd")
                Console.writeLine(e.encoding == .triple64 ? ", u64 triples)" : ")")
                return true
            }
            return
        }
        guard tokenCount >= 4, let address = number(3) else {
            usage("usb tunable [<name> <address>]"); return
        }
        let name = token(2)
        guard let entry = USBTunables.entry(named: name) else {
            Console.writeLine("usb tunable: not a name this table knows"); return
        }
        guard let p = ports.first(where: { $0.index == Int(number(4) ?? 0) }) ?? ports.first else { return }
        let node = entry.owner == .phy ? p.phy : p.drd
        guard adt.property(node, name: name) != nil else {
            Console.writeLine("usb tunable: the tree has no such property on that node"); return
        }
        Console.write("usb tunable: "); Console.write(name)
        Console.write(" at "); Console.writeHex(address); Console.putByte(0x0a)
        let n = Tunables.apply(adt, node, entry, base: address, verbose: true) ?? 0
        Console.write("  "); Console.writeDecimal(UInt64(n)); Console.writeLine(" entries written")
    }

    private static func cmdFramebuffer() {
        #if SPLASH_ANIMATION
        SplashAnimation.stop()                     // whoever types `fb` wants the panel
        #endif
        if Framebuffer.current == nil {
            guard let fb = Framebuffer.discover() else {
                Console.writeLine("fb: the boot arguments carry no framebuffer"); return
            }
            if !fb.prepare() { Console.writeLine("fb: could not map it"); return }
            Framebuffer.current = fb
        }
        guard let fb = Framebuffer.current else { return }

        if tokenCount == 1 { fb.describe(); return }
        if token(1, is: "test") {
            fb.drawTestPattern()
            Console.writeLine("drew the test bars")
            return
        }
        if token(1, is: "clear") {
            guard let rgb = number(2) else { usage("fb clear <rgb>"); return }
            fb.clear(rgb: UInt32(truncatingIfNeeded: rgb))
            Console.writeLine("cleared")
            return
        }
        if token(1, is: "image") {
            guard let address = number(2), let w = number(3), let h = number(4), w > 0, h > 0 else {
                usage("fb image <addr> <width> <height> [x y]"); return
            }
            let x = number(5).map { Int($0) } ?? (fb.width - Int(w)) / 2
            let y = number(6).map { Int($0) } ?? (fb.height - Int(h)) / 2
            fb.blit(image: address, imageWidth: Int(w), imageHeight: Int(h), x: x, y: y)
            Console.write("drew "); Console.writeDecimal(w)
            Console.write("x"); Console.writeDecimal(h)
            Console.write(" at "); Console.writeDecimal(UInt64(x))
            Console.write(","); Console.writeDecimal(UInt64(y)); Console.putByte(0x0a)
            return
        }
        usage("fb [test|clear <rgb>|image <addr> <w> <h> [x y]]")
    }

    private static func cmdAFK() {
        guard let rtkit = coprocessor else {
            Console.writeLine("afk: no coprocessor up yet, run `rtkit dcp` first"); return
        }
        guard let ep = number(1), ep < 0x100 else { usage("afk <endpoint> [messages]"); return }
        let endpoint = UInt8(truncatingIfNeeded: ep)
        let wanted = Int(number(2) ?? 8)
        // The coprocessor keeps talking after its handshake returns — syslog
        // and ioreport settle here. Let that finish before asking for an
        // endpoint, and show anything it says on its own.
        let settle = Timer.now &+ Timer.ticks(milliseconds: 300)
        while Timer.now < settle {
            if let m = rtkit.receive(timeoutMilliseconds: 20) {
                Console.write("  unsolicited from ep "); Console.writeHex(UInt64(m.endpoint), digits: 2)
                Console.write(": "); Console.writeHex(m.message); Console.putByte(0x0a)
            }
        }
        let afk = AFK(rtkit: rtkit, endpoint: endpoint)
        guard afk.start() else { Console.writeLine("afk: the rings did not come up"); return }
        afk.describe()

        // Whatever the endpoint announces on its own once the rings are live.
        var seen = 0
        let deadline = Timer.now &+ Timer.ticks(milliseconds: 2000)
        while seen < wanted && Timer.now < deadline {
            if let m = rtkit.receive(timeoutMilliseconds: 50), m.endpoint == endpoint {
                afk.handle(m.message)
            }
            guard let entry = afk.receive() else { continue }
            Console.write("  msg channel "); Console.writeDecimal(UInt64(entry.channel))
            Console.write(" type "); Console.writeDecimal(UInt64(entry.type))
            Console.write(" size "); Console.writeDecimal(UInt64(entry.size))
            // The payload is a nest of headers, but what a reader wants from
            // it is the names: services, properties. Print runs of text and
            // leave the binary out.
            let bytes = UnsafePointer<UInt8>(bitPattern: UInt(entry.payload))!
            var i = 0
            var runStart = -1
            while i <= Int(entry.size) && i <= 192 {
                let printable = i < Int(entry.size) && bytes[i] >= 0x20 && bytes[i] < 0x7f
                if printable && runStart < 0 { runStart = i }
                if !printable, runStart >= 0 {
                    if i - runStart >= 4 {
                        Console.write("  ")
                        Console.write(UnsafeBufferPointer(start: bytes + runStart, count: i - runStart))
                    }
                    runStart = -1
                }
                i += 1
            }
            Console.putByte(0x0a)
            afk.advance(past: entry)
            seen += 1
        }
        Console.write("  read "); Console.writeDecimal(UInt64(seen)); Console.writeLine(" messages")
    }

    /// The display coprocessor, once `dcp up` has taken it over. A DCP
    /// answers only one takeover per boot, so this is never redone.
    nonisolated(unsafe) static var dcp: DCP? = nil

    /// The DCPEXTs `dcp dp` took over, and the Type-C side of each rear
    /// port, by DCPEXT index. Each DCPEXT answers one takeover per boot.
    nonisolated(unsafe) static var dpDCP: [DCP?] = [nil, nil]
    nonisolated(unsafe) static var dpTypeC: [TypeCDP?] = [nil, nil]

    private static func typeC(_ port: TypeCDPPort) -> TypeCDP {
        if let t = dpTypeC[port.dcpext] { return t }
        let t = TypeCDP(port: port)
        dpTypeC[port.dcpext] = t
        return t
    }

    /// `dcp dp [2|4] [rbr|hbr|hbr2|hbr3]` lights a rear USB-C port (no port:
    /// every one whose PD reports DP + HPD, 2 first). The steps, for
    /// bisecting on the machine: `dcp dp pd|power|phy <port>`; and
    /// `dcp dpcd <port> <addr> [n]` reads the sink's DPCD through the firmware.
    private static func cmdDP() {
        guard let soc = AppleSoC.identify(SysReg.midr), AppleSoC.sameString(soc.name, "t8152") else {
            Console.writeLine("dp: USB-C DP alt mode is only known on t8152 (M6)"); return
        }
        var at = 2
        let step: Int
        if token(2, is: "replug") {
            // dcp dp replug <2|4> [flip|noflip] [clr]: same DCPEXT session.
            guard tokenCount > 3, let r = number(3), let p = TypeCDPPort.j873(receptacle: Int(r)),
                  let d = dpDCP[p.dcpext] else { usage("dcp dp replug <2|4> [flip|noflip] [clr] (after dcp dp)"); return }
            let t = typeC(p)
            var flip = USBPD.dpStatus(usid: p.pdUSID)?.data.flipped ?? false
            var clr = false
            var i = 4
            while i < tokenCount {
                if token(i, is: "flip") { flip = true } else if token(i, is: "noflip") { flip = false }
                else if token(i, is: "clr") { clr = true }
                else if token(i, is: "clk") { t.setClockSource = true }
                i += 1
            }
            Console.write("dp: replug, PHY "); Console.writeLine(flip ? "flipped" : "unflipped")
            _ = d.replugDP(t, flipped: flip, clearCtrl: clr)
            return
        }
        if token(2, is: "iboot") {
            guard tokenCount > 3, let r = number(3), let p = TypeCDPPort.j873(receptacle: Int(r)) else {
                usage("dcp dp iboot <2|4>"); return
            }
            dpDCP[p.dcpext] = DCP.lightDPIBoot(typeC(p), existing: dpDCP[p.dcpext])
            return
        }
        if token(2, is: "init") {
            // dcp dp init <2|4> <rate>: the PHY into the trained state by hand
            // (initDPTX + dpxbar up), to compare registers with a lit machine.
            guard tokenCount > 4, let r = number(3), let p = TypeCDPPort.j873(receptacle: Int(r)),
                  let rate = number(4) else { usage("dcp dp init <2|4> <rate>"); return }
            let t = typeC(p)
            guard t.phyUp else { Console.writeLine("dp: PHY not in DP mode; run dcp dp first"); return }
            t.perform(.setLinkRate(UInt32(truncatingIfNeeded: rate)))
            t.perform(.didChangeLinkConfig)
            return
        }
        if token(2, is: "pd") { step = 1 } else if token(2, is: "power") { step = 2 }
        else if token(2, is: "phy") { step = 3 } else if token(2, is: "regs") { step = 4 } else { step = 0; at = 2 }
        if step != 0 { at = 3 }
        var ports: [TypeCDPPort] = []
        if tokenCount > at, let r = number(at) {
            guard let p = TypeCDPPort.j873(receptacle: Int(r)) else { usage("dcp dp: port is 2 or 4"); return }
            ports = [p]
            at += 1
        } else {
            ports = TypeCDPPort.j873
        }
        var cap = TypeCDPLayout.rateHBR2
        // Trailing flags, any order.
        var quiet = false, writes = false
        while tokenCount > at {
            if token(tokenCount - 1, is: "quiet") { quiet = true; tokenCount -= 1 }
            else if token(tokenCount - 1, is: "writes") { writes = true; tokenCount -= 1 }
            else if let us = settleFlag(token(tokenCount - 1)) { TypeCDP.writeSettle = us; tokenCount -= 1 }
            else { break }
        }
        if tokenCount > at {
            if token(at, is: "rbr") { cap = TypeCDPLayout.rateRBR }
            else if token(at, is: "hbr") { cap = TypeCDPLayout.rateHBR }
            else if token(at, is: "hbr2") { cap = TypeCDPLayout.rateHBR2 }
            else if token(at, is: "hbr3") { cap = TypeCDPLayout.rateHBR3 }
            else { usage("dcp dp [pd|power|phy|regs] [2|4] [rbr|hbr|hbr2|hbr3]"); return }
        }
        for p in ports {
            let t = typeC(p)
            switch step {
            case 1: _ = t.waitForDisplay(timeoutMilliseconds: 3000)
            case 2: Console.writeLine(t.powerUp() ? "dp: powered" : "dp: power failed")
            case 3:
                guard let s = USBPD.dpStatus(usid: p.pdUSID) else { Console.writeLine("dp: no PD status"); continue }
                Console.writeLine(t.phyDPMode(flipped: s.data.flipped) ? "dp: PHY in DP mode" : "dp: PHY failed")
            case 4: t.dumpPHY()
            default:
                // With no port named, skip the ones with nothing plugged in.
                if ports.count > 1, let s = USBPD.dpStatus(usid: p.pdUSID), !s.data.displayReady, !s.data.dpAltMode {
                    Console.write("dp: receptacle "); Console.writeDecimal(UInt64(p.receptacle)); Console.writeLine(": no DP sink")
                    continue
                }
                t.traceWrites = writes
                dpDCP[p.dcpext] = DCP.lightDP(t, rateCap: cap, existing: dpDCP[p.dcpext], quiet: quiet)
            }
        }
    }

    /// DPLIGHT=1 builds: wake both rear ports' PD controllers, give alt mode
    /// the ~20 s it takes to enter after power-on, and light every port with
    /// a sink. Silent on anything but the M6.
    static func lightDisplaysAtBoot() {
        guard let soc = AppleSoC.identify(SysReg.midr), AppleSoC.sameString(soc.name, "t8152") else { return }
        for p in TypeCDPPort.j873 { _ = USBPD.wakeToS0(usid: p.pdUSID, verbose: false) }
        let deadline = Timer.now &+ Timer.ticks(milliseconds: 25_000)
        var any = false
        while !any && Timer.now < deadline {
            for p in TypeCDPPort.j873 {
                if let s = USBPD.dpStatus(usid: p.pdUSID), s.data.dpAltMode { any = true }
            }
            if !any { Timer.delay(microseconds: 500_000) }
        }
        guard any else { Console.writeLine("dp: no USB-C DP sink at boot"); return }
        for p in TypeCDPPort.j873 {
            guard let s = USBPD.dpStatus(usid: p.pdUSID), s.status.plugPresent else { continue }
            dpDCP[p.dcpext] = DCP.lightDP(typeC(p), rateCap: TypeCDPLayout.rateHBR2, existing: dpDCP[p.dcpext])
        }
        // Every DCPEXT we took over keeps running, lit or not.
        DisplayHandoff.capture()
    }

    private static func cmdDPCD() {
        guard tokenCount > 3, let r = number(2), let p = TypeCDPPort.j873(receptacle: Int(r)),
              let addr = number(3) else { usage("dcp dpcd <2|4> <addr> [n]"); return }
        let n = tokenCount > 4 ? Int(number(4) ?? 1) : 1
        guard n >= 1, n <= 16 else { usage("dcp dpcd: 1..16 bytes"); return }
        guard let d = dpDCP[p.dcpext] else { Console.writeLine("dp: run `dcp dp` on that port first"); return }
        var b = [UInt8](repeating: 0, count: n)
        guard d.readDPCD(UInt32(truncatingIfNeeded: addr), into: &b) else { Console.writeLine("dp: DPCD read failed"); return }
        Console.write("dpcd "); Console.writeHex(addr, digits: 4); Console.write(":")
        for v in b { Console.write(" "); Console.writeHex(UInt64(v), digits: 2, prefix: false) }
        Console.putByte(0x0a)
    }

    private static func cmdDCP() {
        if token(1, is: "dp") { cmdDP(); return }
        if token(1, is: "dpcd") { cmdDPCD(); return }
        if tokenCount == 1 || token(1, is: "up") {
            if dcp == nil { dcp = DCP.takeOver() }
            if let d = dcp { d.rtkit.describe() }
            return
        }
        if token(1, is: "power") {
            guard tokenCount > 2, token(2, is: "on") || token(2, is: "off") else { usage("dcp power on|off"); return }
            guard let s = smc else { Console.writeLine("dcp: the SMC is not up, run `rtkit smc` first"); return }
            let on = token(2, is: "on")
            let r = DCP.setHDMIPower(s, on: on)
            Console.write("dcp: HDMI "); Console.write(on ? "on" : "off")
            Console.write(": PCON "); if let v = r.pcon { Console.writeHex(UInt64(v), digits: 2) } else { Console.write("no answer") }
            Console.write(", +5V "); if let v = r.fiveVolt { Console.writeHex(UInt64(v), digits: 2) } else { Console.write("no answer") }
            Console.putByte(0x0a)
            return
        }
        if dcp == nil, !token(1, is: "quiet"), !token(1, is: "verbose") { dcp = DCP.takeOver() }
        guard let d = dcp else { return }
        if token(1, is: "link") { _ = d.startLink(); return }
        if token(1, is: "start") { _ = d.startPipeline(); return }
        if token(1, is: "dptx") || token(1, is: "plug") {
            // Run after `dcp power on` and `dcp start`: brings up ep 0x2a,
            // connects the port and asserts hotplug so the firmware trains.
            let ok = d.startDPTX()
            Console.writeLine(ok ? "dcp: dptx hotplug sent" : "dcp: dptx failed")
            if d.plugged { Console.writeLine("dcp: display plugged (D575)") }
            return
        }
        if token(1, is: "hdmi") {
            // The whole sequence to a picture. Needs `dcp power on` first (the
            // PCON +5V); runs pipeline -> dptx -> mode -> swap and paints bars.
            _ = d.lightHDMI()
            return
        }
        if token(1, is: "quiet") { d.tracing = false; return }
        if token(1, is: "verbose") { d.tracing = true; return }
        if token(1, is: "call"), tokenCount > 2 {
            // By name, with no input: enough for the getters while poking.
            var found = false
            let wanted = token(2)
            IOMFBTags.forEach { e, t in
                guard t[e.methodRange.lowerBound] == wanted.first, e.methodRange.count == wanted.count,
                      (0..<wanted.count).allSatisfy({ t[e.methodRange.lowerBound + $0] == wanted[$0] }),
                      UInt8(truncatingIfNeeded: e.tag >> 24) == UInt8(ascii: "A") else { return true }
                Console.write("  "); Console.writeHex(UInt64(e.tag), digits: 8)
                Console.write(" in "); Console.writeHex(UInt64(e.inLength), digits: 4)
                Console.write(" out "); Console.writeHex(UInt64(e.outLength), digits: 4); Console.putByte(0x0a)
                guard let l = d.link, e.inLength <= 0x2000, e.outLength <= 0x100 else { return false }
                var i = [UInt8](repeating: 0, count: Int(e.inLength))
                var o = [UInt8](repeating: 0, count: Int(e.outLength))
                let r = i.withUnsafeMutableBytes { ib in
                    o.withUnsafeMutableBytes { ob in l.call(tag: e.tag, input: UnsafeRawBufferPointer(ib), output: ob) }
                }
                Console.write(r == .ok ? "  out:" : "  failed")
                if r == .ok { for b in o.prefix(32) { Console.write(" "); Console.writeHex(UInt64(b), digits: 2, prefix: false) } }
                Console.putByte(0x0a)
                found = true
                return false
            }
            if !found { Console.writeLine("dcp: no such A method in this firmware's table") }
            return
        }
        usage("dcp [up|power on|off|link|start|dptx|hdmi|dp [2|4]|dpcd|call <method>|quiet|verbose]")
    }

    private static func cmdSMC() {
        if smc == nil {
            Console.writeLine("smc: not up yet, run `rtkit smc` first")
            return
        }
        guard let client = smc else { return }
        if tokenCount > 1, token(1, is: "keys") {
            for i in 0..<8 {
                guard let k = client.key(atIndex: UInt32(i)) else { break }
                Console.write("  ["); Console.writeDecimal(UInt64(i)); Console.write("] ")
                SMC.writeKeyName(k); Console.putByte(0x0a)
            }
            return
        }
        if tokenCount > 1, token(1, is: "write") {
            guard tokenCount > 3, tokens[5] == 4, tokens[7] % 2 == 0, tokens[7] > 0, tokens[7] <= 64 else {
                usage("smc write <four-character key> <hex bytes, up to 32>"); return
            }
            var key: UInt32 = 0
            for i in 0..<4 { key = key << 8 | UInt32(line[tokens[4] + i]) }
            let hex = token(3)
            var bytes = [UInt8](repeating: 0, count: hex.count / 2)
            func nibble(_ c: UInt8) -> UInt8? {
                switch c {
                case 0x30...0x39: return c - 0x30
                case 0x61...0x66: return c - 0x61 + 10
                case 0x41...0x46: return c - 0x41 + 10
                default: return nil
                }
            }
            for i in 0..<bytes.count {
                guard let h = nibble(hex[i * 2]), let l = nibble(hex[i * 2 + 1]) else {
                    usage("smc write <key> <hex bytes, no 0x>"); return
                }
                bytes[i] = h << 4 | l
            }
            guard let r = bytes.withUnsafeBytes({ client.write(key: key, bytes: $0) }) else {
                Console.writeLine("smc: no answer"); return
            }
            Console.write("  "); SMC.writeKeyName(key)
            Console.write(" <- "); Console.writeDecimal(UInt64(bytes.count))
            Console.write(" bytes, result "); Console.writeHex(UInt64(r), digits: 2); Console.putByte(0x0a)
            return
        }
        guard tokenCount > 1, tokens[3] == 4 else { usage("smc <four-character key> | smc keys | smc write <key> <hex>"); return }
        var key: UInt32 = 0
        for i in 0..<4 { key = key << 8 | UInt32(line[tokens[2] + i]) }
        guard let r = client.read(key: key) else { Console.writeLine("smc: no answer"); return }
        Console.write("  "); SMC.writeKeyName(key)
        Console.write(" = "); Console.writeHex(r.value, digits: 8)
        Console.write("  size "); Console.writeDecimal(r.size)
        Console.write("  result "); Console.writeHex(UInt64(r.result), digits: 2)
        Console.putByte(0x0a)
    }

    private static func cmdPower() {
        guard let adt = Platform.adt, let armIO = Platform.armIO, let pm = Platform.pmgr else {
            Console.writeLine("power: no power manager in the device tree"); return
        }
        if tokenCount == 1 {
            Console.write("  "); Console.writeDecimal(UInt64(pm.deviceCount))
            Console.writeLine(" power domains; `power <device>` for one arm-io node")
            return
        }
        if token(1, is: "ps") {
            // power ps <addr> [on]: the domain behind a PS word, its parents,
            // and (on) power it parents-first, leaving any word already on alone.
            guard tokenCount >= 3, let want = number(2) else { usage("power ps <addr> [on]"); return }
            var found: Int? = nil
            for i in 0..<pm.deviceCount where pm.address(ofDevice: i) == want { found = i; break }
            guard let dev = found else { Console.writeLine("power: no domain at that address"); return }
            func show(_ i: Int, _ depth: Int) {
                guard depth < 6 else { return }
                for _ in 0...depth { Console.write("  ") }
                Console.write(pm.name(i))
                if let a = pm.address(ofDevice: i), let v = pm.status(ofDevice: i) {
                    Console.write("  "); Console.writeHex(a, digits: 10); Console.write(" = "); Console.writeHex(UInt64(v), digits: 8)
                } else { Console.write("  (virtual)") }
                Console.putByte(0x0a)
                let (a, b) = pm.parents(i)
                for pid in [a, b] where pid != 0 { if let pi = pm.index(ofID: pid) { show(pi, depth + 1) } }
            }
            show(dev, 0)
            if tokenCount >= 4, token(3, is: "on") {
                func up(_ i: Int, _ depth: Int) {
                    guard depth < 6 else { return }
                    let (a, b) = pm.parents(i)
                    for pid in [a, b] where pid != 0 { if let pi = pm.index(ofID: pid) { up(pi, depth + 1) } }
                    if let addr = pm.address(ofDevice: i) { _ = TypeCDP.powerWordOn(addr) }
                }
                up(dev, 0)
                Console.writeLine("  after:")
                show(dev, 0)
            }
            return
        }
        // `power <device> on|off` is the only thing in the monitor that changes
        // what the machine is doing rather than reporting it. It exists because
        // reading some blocks' registers needs them powered — the ISP's version
        // is the first — and because doing that for the first time behind a
        // fixup would be a bad way to find out it hangs.
        if tokenCount >= 3, token(2, is: "on") || token(2, is: "off") {
            guard let node = adt.child(armIO, named: token(1)) else {
                Console.write("power: no /arm-io/"); Console.write(token(1)); Console.putByte(0x0a)
                return
            }
            let on = token(2, is: "on")
            let before = pm.isPowered(adt, node)
            let ok = pm.setPower(adt, node, on: on)
            let after = pm.isPowered(adt, node)
            Console.write("  "); Console.write(token(1))
            Console.write(on ? ": on" : ": off")
            Console.write(ok ? "  (all gates agreed)" : "  (a gate did not answer)")
            // Three states, not two. A node whose gates are all virtual has no
            // register of its own to read, and calling that "off" would report
            // the thing we just turned on as off — which is what it did.
            func say(_ state: Bool?) {
                switch state {
                case .some(true): Console.write("on")
                case .some(false): Console.write("off")
                case nil: Console.write("up to its parents")
                }
            }
            Console.write("  was "); say(before)
            Console.write(", now "); say(after); Console.putByte(0x0a)
            return
        }
        guard let node = adt.child(armIO, named: token(1)) else {
            Console.write("power: no /arm-io/"); Console.write(token(1)); Console.putByte(0x0a)
            return
        }
        pm.describe(adt, node)
        switch pm.isPowered(adt, node) {
        case .some(true): Console.writeLine("  -> powered")
        case .some(false): Console.writeLine("  -> powered down")
        case nil: Console.writeLine("  -> no gates of its own")
        }
    }

    /// The PCIe root complex. `pcie` reports it, reading registers only when
    /// the power manager says the block is on; `pcie init` runs m1n1's
    /// `pcie_init`, which `boot` does on its own unless told `nopcie`. The
    /// falsifiable check is `port 0 ... link up` afterwards, and a kernel
    /// that enumerates something behind the root port.
    private static func cmdPCIe() {
        guard let adt = Platform.adt, let armIO = Platform.armIO else {
            Console.writeLine("pcie: no Apple device tree (not an iBoot boot)"); return
        }
        guard let pm = Platform.pmgr else { Console.writeLine("pcie: no power manager in the device tree"); return }
        guard let pcie = PCIeLayout.discover(adt, armIO: armIO) else {
            Console.writeLine(PCIeLayout.hasController(adt) ? "pcie: /arm-io/apcie is a generation this does not bring up"
                                                            : "pcie: no /arm-io/apcie in the device tree")
            return
        }
        if tokenCount > 1, token(1, is: "init") {
            if PCIe.initialized { Console.writeLine("pcie: already initialized"); return }
            PCIe.initialized = PCIe.initialize(pcie, adt, armIO: armIO, pmgr: pm)
            return
        }
        PCIe.describe(pcie, adt, armIO: armIO, pmgr: pm)
    }

    /// The SART, read-only. It is the IOMMU ANS sits behind, and unlike a DART
    /// it does not translate — it is a list of sixteen physical ranges the
    /// device is allowed to reach.
    ///
    /// Reading it needs the block powered, and on this machine iBoot leaves it
    /// that way, but `power sart-ans` says so before this goes near a register:
    /// a gated read hangs rather than aborting.
    private static func cmdSART() {
        guard let adt = Platform.adt, let armIO = Platform.armIO else {
            Console.writeLine("sart: no Apple device tree"); return
        }
        let name = tokenCount > 1 ? token(1) : FDT.buf("sart-ans")
        guard let sart = SART.named(adt, armIO: armIO, name) else {
            Console.write("sart: no /arm-io/")
            Console.write(name)
            Console.writeLine("  (or a version we have not ported)")
            return
        }
        sart.describe()
    }

    private static func cmdDART() {
        guard let adt = Platform.adt, let armIO = Platform.armIO else {
            Console.writeLine("dart: no Apple device tree"); return
        }
        if tokenCount == 1 {
            // Device tree only. Reading a powered-down DART's registers
            // hangs the machine, so enumeration never touches hardware.
            Console.writeLine("  name              base        type   (from the device tree)")
            DART.forEach(adt, armIO: armIO) { name, node, dart in
                DART.describeFromTree(adt, name, node, dart)
                return true
            }
            Console.writeLine("  `dart <name>` reads registers: only for a block you believe is powered")
            return
        }
        guard let dart = DART.named(adt, armIO: armIO, token(1)) else {
            Console.write("dart: no such DART: "); Console.write(token(1)); Console.putByte(0x0a)
            return
        }
        // Reading a gated block never returns. Check before we touch it.
        if let pm = Platform.pmgr, let node = DART.node(adt, armIO: armIO, token(1)),
           pm.isPowered(adt, node) == false {
            Console.write("dart: "); Console.write(token(1))
            Console.writeLine(" is powered down; reading its registers would hang the machine")
            Console.writeLine("      (`power <name>` shows the gates)")
            return
        }
        if tokenCount >= 3, token(2, is: "map") || token(2, is: "unmap") {
            let mapping = token(2, is: "map")
            guard let stream = number(3), let iova = number(4) else {
                usage("dart <name> map <stream> <iova> <pa> [pages] | unmap <stream> <iova> [pages]"); return
            }
            if mapping {
                guard let pa = number(5) else { usage("dart <name> map <stream> <iova> <pa> [pages]"); return }
                let pages = Int(number(6) ?? 1)
                let ok = dart.map(stream: Int(stream), iova: iova, to: PhysicalAddress(pa), pages: pages)
                Console.writeLine(ok ? "mapped" : "dart: map failed")
            } else {
                dart.unmap(stream: Int(stream), iova: iova, pages: Int(number(5) ?? 1))
                Console.writeLine("unmapped")
            }
            dart.dumpWalk(stream: Int(stream), iova: iova)
            return
        }

        // `dart <name> <iova>` walks; `dart <name>` dumps what is mapped.
        if let iova = number(2) {
            let stream = number(3).map { Int($0) } ?? firstTranslatingStream(dart)
            dart.dumpWalk(stream: stream, iova: iova)
            if let pa = dart.translate(stream: stream, iova: iova) {
                Console.write("  translates to "); Console.writeHex(pa.raw); Console.putByte(0x0a)
            }
            return
        }
        dart.describe(name: token(1))
        for s in 0..<dart.kind.streamCount where dart.translationEnabled(stream: s) {
            Console.write("  stream "); Console.writeDecimal(UInt64(s))
            Console.write(": TCR "); Console.writeHex(UInt64(dart.tcr(stream: s)), digits: 8)
            for i in 0..<dart.kind.ttbrCount {
                if let root = dart.tableRoot(stream: s, index: i) {
                    Console.write("  TTBR"); Console.writeDecimal(UInt64(i))
                    Console.write(" "); Console.writeHex(root.raw, digits: 10)
                }
            }
            Console.putByte(0x0a)
            dart.dumpMappings(stream: s, limit: 8)
        }
    }

    private static func firstTranslatingStream(_ dart: DART) -> Int {
        for s in 0..<dart.kind.streamCount where dart.translationEnabled(stream: s) { return s }
        return 0
    }

    private static func cmdIRQ() {
        if tokenCount >= 2, token(1, is: "test") { Interrupts.selfTest(); return }
        if tokenCount >= 3, token(1, is: "uart") {
            let on = token(2, is: "on")
            if !on && !token(2, is: "off") { usage("irq [uart on|off]"); return }
            if Console.setReceiveInterrupts(on) {
                Console.write("console receive interrupts ")
                Console.writeLine(on ? "on" : "off")
                if on { Interrupts.enableCPU() }
            } else {
                Console.writeLine("irq: no AIC or no UART interrupt in the device tree")
            }
            return
        }
        Interrupts.dump()
    }

    private static func cmdTimer() {
        if tokenCount > 1, token(1, is: "off") {
            Interrupts.startTimer(hz: 0)
            Console.writeLine("timer off")
            return
        }
        guard let hz = number(1), hz > 0, hz <= 100_000 else { usage("timer <hz> | timer off"); return }
        Interrupts.startTimer(hz: hz)
        Console.write("timer at "); Console.writeDecimal(hz); Console.writeLine(" Hz")
    }

    /// Raise (or lower) the s5l console's line rate — m1n1's proxy `P_SET_BAUD`,
    /// which is the only thing that calls `uart_setbaud`. Straight off iBoot the
    /// UART is at 115200; `baud 1500000` matches what m1n1 and the desk rig use.
    private static func cmdBaud() {
        guard let rate = number(1), rate >= 300, rate <= 6_000_000 else {
            usage("baud <rate>   set the s5l console line rate, e.g. baud 1500000"); return
        }
        // Say it, and get it out at the current rate, before the divisor moves —
        // this line is the operator's cue to switch the terminal to match.
        Console.write("baud -> "); Console.writeDecimal(rate); Console.writeLine("  — switch your terminal now")
        Console.flush()
        if !Console.setBaud(UInt32(truncatingIfNeeded: rate)) {
            Console.writeLine("baud: this console has no divisor; unchanged")
        }
    }

    private static func cmdWatchdog() {
        guard let wdt = Platform.watchdog else { Console.writeLine("wdt: no watchdog in the device tree"); return }
        if tokenCount > 1 {
            if token(1, is: "off") {
                wdt.disable()
                Platform.watchdogTimeout = 0
                Console.writeLine("wdt off")
                return
            }
            guard let s = number(1), s > 0, s <= 600 else { usage("wdt [seconds|off]"); return }
            Platform.watchdogTimeout = UInt32(s)
            wdt.arm(seconds: Platform.watchdogTimeout)
        }
        if Platform.watchdogTimeout == 0 {
            Console.writeLine("wdt off")
        } else {
            Console.write("wdt armed, "); Console.writeDecimal(UInt64(Platform.watchdogTimeout))
            Console.writeLine(" s without progress reboots")
        }
    }

    private static func cmdReboot() {
        if let wdt = Platform.watchdog {
            Console.writeLine("rebooting via the watchdog...")
            Console.flush()
            wdt.reset()
        }
        if CPU.currentEL == .el1 {
            // PSCI SYSTEM_RESET through the conduit a hypervisor (or QEMU)
            // provides to EL1. Returns only if nobody implements it.
            Console.writeLine("rebooting via PSCI...")
            Console.flush()
            _ = cpu_hvc(0x8400_0009, 0, 0, 0)
        }
        Console.writeLine("reboot: no watchdog in the device tree and no PSCI conduit here")
    }

    private static func cmdBootargs() {
        if tokenCount == 1 {
            Console.write("bootargs = "); Console.write(UnsafeBufferPointer(start: bootargs, count: bootargsLength)); Console.putByte(0x0a)
            return
        }
        if tokenCount == 2 && token(1, is: "clear") { bootargs[0] = 0; Console.writeLine("bootargs cleared"); return }
        // everything after the command word, spacing preserved
        let start = tokens[2]
        let len = min(lineLength - start, bootargsCapacity - 1)
        for i in 0..<len { bootargs[i] = line[start + i] }
        bootargs[len] = 0
        Console.write("bootargs = "); Console.write(UnsafeBufferPointer(start: bootargs, count: len)); Console.putByte(0x0a)
    }

    private static func cmdBoot() {
        let u: StaticString = "boot <image> [dtb] [initrd <addr> <size>] [keepwdt] [asis] [nopcie] [nofb] [freebsd]"
        guard let image = number(1) else { usage(u); return }
        var dtb = Platform.dtbAddress
        var initrd: (PhysicalAddress, UInt64)? = nil
        var keepWatchdog = false
        var asIs = false
        var bringUpPCIe = true
        var keepFramebuffer = true
        var payload = PayloadKind.linux
        var i = 2
        while i < tokenCount {
            if token(i, is: "initrd") {
                guard let a = number(i + 1), let s = number(i + 2) else { usage(u); return }
                initrd = (PhysicalAddress(a), s); i += 3
            } else if token(i, is: "keepwdt") {
                keepWatchdog = true; i += 1
            } else if token(i, is: "asis") {
                asIs = true; i += 1
            } else if token(i, is: "nopcie") {
                bringUpPCIe = false; i += 1
            } else if token(i, is: "nofb") {
                keepFramebuffer = false; i += 1
            } else if token(i, is: "freebsd") {
                payload = .freebsd; i += 1
            } else if let v = number(i) {
                dtb = v; i += 1
            } else { usage(u); return }
        }
        if dtb == 0 { Console.writeLine("boot: no DTB (none received at entry); pass one"); return }
        let args = bootargsLength > 0 ? UnsafeBufferPointer(start: bootargs, count: bootargsLength) : nil
        _ = Loader.bootLinux(image: PhysicalAddress(image), dtb: PhysicalAddress(dtb), initrd: initrd,
                             bootargs: args, keepWatchdog: keepWatchdog, editDeviceTree: !asIs,
                             bringUpPCIe: bringUpPCIe, bringUpUSB: usbOnBoot,
                             keepFramebuffer: keepFramebuffer, payload: payload)
    }

    /// What is appended after the image, in m1n1's format — the thing a stage 2
    /// on the ESP carries instead of waiting for a `load` over the console.
    ///
    /// The region starts at `__image_end`, which is also the end of the file:
    /// `Tools/padimage.py` zero-fills the binary up to image_size, so `cat
    /// polar-boot.bin payload…` lands exactly there. Read-only; it reports what
    /// it found and acts on none of it.
    private static func cmdPayloads() {
        var start = Platform.imageEnd.raw
        if tokenCount > 1 && token(1, is: "boot") {
            // What startup already tried. Here on demand, for an image that was
            // loaded rather than booted.
            if !Loader.bootAppendedPayloads(force: true) {
                Console.writeLine("payloads: nothing appended that can be booted")
            }
            return
        }
        if tokenCount > 1 {
            guard let a = number(1) else { usage("payloads [<addr>|boot]"); return }
            start = a
        }
        let ramEnd = Platform.ramBase.raw + Platform.ramSize
        guard start >= Platform.ramBase.raw, start < ramEnd,
              let base = UnsafeRawPointer(bitPattern: UInt(start)) else {
            Console.writeLine("payloads: that address is not in RAM"); return
        }
        // Nothing says how long the region is — m1n1 does not bound it either,
        // and relies on the terminator. Stopping at the end of RAM is the one
        // bound that is always true.
        let region = UnsafeRawBufferPointer(start: base, count: Int(ramEnd - start))

        Console.write("  region    "); Console.writeHex(start)
        Console.write(" .. "); Console.writeHex(ramEnd); Console.putByte(0x0a)

        var found = 0
        let end = PayloadScan.walk(region) { item in
            found += 1
            Console.write("  ")
            switch item {
            case .variable(let v):
                Console.write("variable   ")
                Console.write(UnsafeBufferPointer(start: v.baseAddress!
                    .assumingMemoryBound(to: UInt8.self), count: v.count))
                Console.putByte(0x0a)
            case .deviceTree(let t):
                Console.write("devicetree ")
                Console.writeHex(UInt64(UInt(bitPattern: t.baseAddress!)))
                Console.write("  size "); Console.writeHex(UInt64(t.count), digits: 8)
                // Which machine it is for is the only thing m1n1 reads before
                // deciding to keep it, so it is the thing worth printing.
                if let fdt = FDT(at: UInt64(UInt(bitPattern: t.baseAddress!))),
                   let c = fdt.property(fdt.root, "compatible") {
                    Console.write("  "); Console.write(c.string)
                }
                Console.putByte(0x0a)
            case .kernel(let k):
                Console.write("kernel     ")
                Console.writeHex(UInt64(UInt(bitPattern: k.baseAddress!)))
                Console.write("  to the end of the region, ")
                Console.writeHex(UInt64(k.count), digits: 8)
                Console.writeLine("  (an in-line kernel has no length)")
            case .initramfs(let c):
                Console.write("initramfs  ")
                Console.writeHex(UInt64(UInt(bitPattern: c.baseAddress!)))
                Console.write("  size "); Console.writeHex(UInt64(c.count), digits: 8)
                Console.putByte(0x0a)
            }
        }

        if found == 0 { Console.writeLine("  nothing appended") }
        Console.write("  end: ")
        switch end {
        case .end: Console.writeLine("terminator (four zero bytes, an IMG4, or the region ran out)")
        case .kernel: Console.writeLine("a kernel, which ends the scan — nothing may follow one")
        case .compressed:
            Console.writeLine("a gzip or XZ payload; we carry no inflater and it cannot be skipped")
        case .unknown(let at):
            Console.write("unknown magic at +"); Console.writeHex(UInt64(at), digits: 8)
            Console.writeLine("  (anything after it is unreachable)")
        case .truncated(let at):
            Console.write("an item at +"); Console.writeHex(UInt64(at), digits: 8)
            Console.writeLine(" claims a length past the end of the region")
        }
    }

    /// Hand the machine to a peer bootloader rather than to a Linux payload.
    /// The difference is what lands in x0: boot_args, not a device tree. See
    /// `Sources/Loader/Chainload.swift` for why that is not a detail.
    private static func cmdChainload() {
        let use: StaticString = "chainload <image> [entry <off>] [nowdt]"
        guard let image = number(1) else { usage(use); return }
        var entryOffset: UInt64 = 0
        var keepWatchdog = true
        var i = 2
        while i < tokenCount {
            if token(i, is: "entry") {
                guard let v = number(i + 1) else { usage(use); return }
                entryOffset = v; i += 2
            } else if token(i, is: "nowdt") {
                keepWatchdog = false; i += 1
            } else { usage(use); return }
        }
        _ = Loader.chainload(image: PhysicalAddress(image), entryOffset: entryOffset,
                             keepWatchdog: keepWatchdog)
    }

    /// Dump a node of a flattened device tree, and with `prepare` the tree
    /// `boot` would actually hand over — which is the only way to see the
    /// /chosen/framebuffer node on a machine with no payload to boot yet.
    private static func cmdFDT() {
        var address = Platform.dtbAddress
        var pathAt = 1
        // An address is a token that is neither a path nor `prepare`, so the
        // tree we were handed stays the default however it is addressed.
        if pathAt < tokenCount, token(pathAt)[0] != UInt8(ascii: "/"), !token(pathAt, is: "prepare"),
           let given = number(pathAt) {
            address = given; pathAt += 1
        }
        if address == 0 { usage("fdt <addr> [prepare] [path]   (no DTB came with us)"); return }
        if pathAt < tokenCount, token(pathAt, is: "prepare") {
            pathAt += 1
            let args = bootargsLength > 0 ? UnsafeBufferPointer(start: bootargs, count: bootargsLength) : nil
            let panel = Framebuffer.current ?? Framebuffer.discover()
            let memory = TopOfMemory.usableRAM.map { (PhysicalAddress($0.base), $0.size) }
            guard let (prepared, size) = Loader.prepareDeviceTree(PhysicalAddress(address), initrd: nil,
                                                                  bootargs: args, framebuffer: panel,
                                                                  memory: memory) else {
                Console.writeLine("fdt: prepare failed"); return
            }
            address = prepared.raw
            Console.write("prepared at "); Console.writeHex(address)
            Console.write("  size "); Console.writeHex(size, digits: 8); Console.putByte(0x0a)
        }
        guard let fdt = FDT(at: address) else { Console.writeLine("fdt: no device tree there"); return }
        fdt.forEachReservation { a, s in
            Console.write("  /memreserve/ "); Console.writeHex(a)
            Console.write("  "); Console.writeHex(s, digits: 8); Console.putByte(0x0a)
        }
        let node: FDT.Node?
        if pathAt < tokenCount {
            node = fdt.node(atPath: token(pathAt))
        } else {
            node = fdt.node(atPath: "/chosen")
        }
        guard let target = node else { Console.writeLine("fdt: no such node"); return }
        if pathAt < tokenCount { Console.write("  "); Console.write(token(pathAt)) } else { Console.write("  /chosen") }
        Console.putByte(0x0a)
        fdt.forEachProperty(target) { name, value in dumpProperty(name, value, indent: 4); return true }
        fdt.forEachChild(target) { child in
            Console.write("    "); Console.write(fdt.name(of: child)); Console.writeLine(" {")
            fdt.forEachProperty(child) { name, value in dumpProperty(name, value, indent: 6); return true }
            return true
        }
    }

    /// One property: strings as strings, everything else as 32-bit cells.
    private static func dumpProperty(_ name: UnsafeBufferPointer<UInt8>, _ p: FDTProperty, indent: Int) {
        for _ in 0..<indent { Console.putByte(0x20) }
        Console.write(name)
        for _ in name.count..<max(name.count, 22) { Console.putByte(0x20) }
        let bytes = p.bytes
        if bytes.count == 0 { Console.writeLine(""); return }
        // A string, or a list of them, ends in NUL and has no empty runs:
        // stride = 10240 is 00 00 28 00, and 0x28 is '(' — printable bytes
        // alone are not evidence.
        var text = bytes.count > 1 && bytes[bytes.count - 1] == 0
        var run = 0
        for i in 0..<bytes.count {
            let b = bytes[i]
            if b == 0 {
                if run == 0 { text = false }
                run = 0
            } else if b >= 0x20 && b <= 0x7e {
                run += 1
            } else {
                text = false
            }
        }
        if text {
            var start = 0
            while start < bytes.count - 1 {
                var end = start
                while end < bytes.count && bytes[end] != 0 { end += 1 }
                if end > start {
                    if start > 0 { Console.write(" ") }
                    Console.write(UnsafeBufferPointer(rebasing: bytes[start..<end]))
                }
                start = end + 1
            }
            Console.putByte(0x0a)
            return
        }
        Console.write("<")
        var i = 0
        while i * 4 < bytes.count && i < 8 {
            if i > 0 { Console.write(" ") }
            Console.writeHex(UInt64(p.u32(at: i) ?? 0), digits: 8)
            i += 1
        }
        if i * 4 < bytes.count { Console.write(" ...") }
        Console.writeLine(">")
    }

    private static func cmdSave() {
        guard let address = number(1), let size = number(2) else { usage("save <addr> <size>"); return }
        SerialSave.send(from: address, size: size)
    }

    /// Apple's own tree: iBoot leaves it in memory and boot_args says where.
    /// Printing the pair is enough to fetch it with `save`.
    private static func cmdADT() {
        if token(1, is: "seg") { cmdADTSegments(); return }
        if token(1, is: "args") { cmdADTArgs(); return }
        guard let args = Platform.bootArgs else {
            Console.writeLine("adt: no boot arguments (this is not an iBoot boot)"); return
        }
        Console.write("  adt     "); Console.writeHex(args.deviceTreePhysical, digits: 10)
        Console.write("  size "); Console.writeHex(UInt64(args.deviceTreeLength), digits: 8)
        Console.putByte(0x0a)
        if let tree = Platform.adt, let model = tree.property(tree.root, "model") {
            Console.write("  model   "); Console.write(model.string); Console.putByte(0x0a)
        }
        Console.write("  save it with: save "); Console.writeHex(args.deviceTreePhysical)
        Console.write(" "); Console.writeDecimal(UInt64(args.deviceTreeLength)); Console.putByte(0x0a)
    }

    /// `adt seg <path> [va]`: a coprocessor's live `segment-ranges` (iBoot
    /// adds them; static device trees have none), and where `va` lands physically.
    private static func cmdADTSegments() {
        guard tokenCount >= 3 else { usage("adt seg <path> [va]"); return }
        guard let tree = Platform.adt, let node = tree.node(atPath: token(2)),
              let r = tree.property(node, "segment-ranges") else {
            Console.writeLine("adt seg: no such node or no segment-ranges"); return
        }
        let va = number(3)
        for i in 0..<(r.length / 32) {
            guard let pa = r.u64(at: i * 4), let dva = r.u64(at: i * 4 + 1),
                  let remap = r.u64(at: i * 4 + 2), let size = r.u32(at: i * 8 + 6) else { continue }
            Console.write("  pa "); Console.writeHex(pa, digits: 10)
            Console.write(" iova "); Console.writeHex(dva, digits: 10)
            Console.write(" remap "); Console.writeHex(remap, digits: 10)
            Console.write(" size "); Console.writeHex(UInt64(size), digits: 8); Console.putByte(0x0a)
            if let va {
                for base in [dva, remap] where base != 0 && va >= base && va < base + UInt64(size) {
                    Console.write("  va "); Console.writeHex(va); Console.write(" -> pa ")
                    Console.writeHex(pa + (va - base), digits: 10); Console.putByte(0x0a)
                }
            }
        }
    }

    /// `adt args <pa> <text...>`: write the rest of the line, NUL-terminated,
    /// at `pa` and clean it to PoC — a coprocessor's boot-args buffer, which
    /// its firmware reads uncached from DRAM.
    private static func cmdADTArgs() {
        guard tokenCount >= 4, let pa = number(2) else { usage("adt args <pa> <text...>"); return }
        let p = UnsafeMutablePointer<UInt8>(bitPattern: UInt(pa))!
        var n = 0
        for t in 3..<tokenCount {
            if t > 3 { p[n] = 0x20; n += 1 }
            for c in token(t) { p[n] = c; n += 1 }
        }
        p[n] = 0; n += 1
        var off = 0
        while off < n + 64 { CPU.Cache.cleanToPoC(pa + UInt64(off)); off += 64 }
        Console.write("  wrote "); Console.writeDecimal(UInt64(n)); Console.write(" bytes at ")
        Console.writeHex(pa, digits: 10); Console.putByte(0x0a)
    }

    private static func cmdWalk() {
        guard let va = number(1) else { usage("walk <va>"); return }
        guard let table = MMU.kernelTable else { Console.writeLine("walk: MMU not set up"); return }
        Console.write("walk "); Console.writeHex(va); Console.writeLine(":")
        table.dumpWalk(VirtualAddress(va))
    }

    private static func cmdV2P() {
        guard let va = number(1) else { usage("v2p <va>"); return }
        Console.writeHex(va); Console.write(" -> ")
        guard let r = MMU.translate(VirtualAddress(va)) else { Console.writeLine("unmapped"); return }
        Console.writeHex(r.physical.raw)
        Console.write("  L"); Console.writeDecimal(UInt64(r.level))
        Console.write(r.entry.memoryType == .device ? " device" : " normal")
        Console.write(r.entry.isWritable ? " RW" : " RO")
        Console.writeLine(r.entry.isExecutable ? " X" : " XN")
    }
}

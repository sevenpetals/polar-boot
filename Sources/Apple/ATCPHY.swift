// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Wake the Apple Type-C (ATC) USB-C PHY on t8142, so U-Boot's dwc3 clocks up
// and a mass-storage stick enumerates. m1n1's minimal USB2 path assumes iBoot
// left the PHY running (true on the M1); on t8142 iBoot leaves the PHY core
// clamped and reset-held (POWER_CTRL reads 0x4), and register pokes alone will
// not wake it — the small-sleep handshake never completes until the PHY's own
// microcontroller is running. So the real bring-up, ported from the FreeBSD
// t6041 driver (`apple_atcphy_t6041.c`, same t8132 PHY IP) and the probe script
// `acio_probe16.py`, is three parts:
//
//   A. the sleep/clamp/reset handshake on ATCPHY_CFG (SLEEP_B_SML/BIG in→out,
//      clear CLAMP, AHB clock, APB reset),
//   B. the CMN/RX-A/TX-A sleep-control overrides on ACIOPHY_TOP,
//   C. start the PHY's on-die microcontroller (mxwrap IDLE_CTRL/CPU_CTRL) and
//      boot RTKit on it so its firmware loads its tunables (UC_TNBL_DONE), then
//      release ACIOPHY_RESET_N last.
//
// RTKit is the already-proven `RTKit`/`ASC` stack; the PHY firmware owns its
// buffers in its own SRAM, so this is the `usesDeviceMemory` (SMC) flavour —
// no DART, no allocation. The bring-up is best-effort around RTKit: the gate is
// UC_TNBL_DONE, not the RTKit handshake succeeding.
//
// Only the USB2 slow-speed path is needed for a storage stick; the CIO/USB3
// crossbar, PLL and lane calibration are deliberately skipped.

import _Volatile

enum ATCPHY {
    // The sub-blocks inside atc-phy reg[2] (the ACIOPHY_TOP core). t8142
    // compressed the t6041 high offsets 16x (POWER_CTRL is +0x20000, not
    // +0x200000). MXWRAP is derived (t6041 ACIOPHY_TOP+0x140000, /16) and
    // printed for live confirmation.
    private static let cfgOffset: UInt64 = 0x20000       // ATCPHY_CFG (POWER_CTRL)
    private static let mxwrapOffset: UInt64 = 0x14000     // MXWRAP core + mailbox

    // ATCPHY_CFG block (POWER_DOWN_CONTROL_0/1)
    private static let pdc0: UInt64 = 0x00
    private static let pdc1: UInt64 = 0x04
    private static let ahbClkReq: UInt64 = 0x28
    private static let sleepSmlIn: UInt32 = 1 << 0        // PDC0
    private static let sleepBigIn: UInt32 = 1 << 1
    private static let clampEn: UInt32 = 1 << 2
    private static let apbResetN: UInt32 = 1 << 3
    private static let acioResetN: UInt32 = 1 << 4
    private static let sleepSmlOut: UInt32 = 1 << 0       // PDC1
    private static let sleepBigOut: UInt32 = 1 << 1
    private static let ahbClkAck: UInt32 = 1 << 8

    // ACIOPHY_TOP block
    private static let cfg0Top: UInt64 = 0x0c
    private static let cfg1Top: UInt64 = 0x10
    private static let cfgSlpCtrl: UInt64 = 0x120
    private static let ucCtrlReg: UInt64 = 0x260
    private static let ucTnblDone: UInt32 = 1 << 10

    // MXWRAP (mxwrap-acio) CPU control
    private static let mxIdleCtrl: UInt64 = 0x40
    private static let mxCpuCtrl: UInt64 = 0x28
    private static let mxCpuRun: UInt32 = 0x10

    struct Windows {
        let acioTop: UInt64
        let cfg: UInt64
        let mxwrapCPU: UInt64
        let usb2phy: UInt64
    }

    // MARK: - MMIO helpers

    private static func reg32(_ a: UInt64) -> VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: UInt(a)) }
    private static func load(_ a: UInt64) -> UInt32 { reg32(a).load() }
    private static func store(_ a: UInt64, _ v: UInt32) { reg32(a).store(v) }
    private static func setBits(_ a: UInt64, _ bits: UInt32) { let r = reg32(a); r.store(r.load() | bits); Timer.delay(microseconds: 1) }
    private static func clearBits(_ a: UInt64, _ bits: UInt32) { let r = reg32(a); r.store(r.load() & ~bits); Timer.delay(microseconds: 1) }

    /// Poll a bit to a value within `microseconds`; false on timeout.
    private static func waitBit(_ a: UInt64, _ mask: UInt32, set: Bool, microseconds us: UInt64) -> Bool {
        let want: UInt32 = set ? mask : 0
        let deadline = Timer.now &+ Timer.ticks(microseconds: us)
        while true {
            if load(a) & mask == want { return true }
            if Timer.now >= deadline { return load(a) & mask == want }
        }
    }

    private static func note(_ w: UInt64, _ label: StaticString) {
        Console.write(label); Console.writeHex(w, digits: 9)
    }

    // MARK: - window resolution

    /// Resolve `/arm-io/atc-phy<port>`'s core and usb2phy windows to absolute
    /// addresses, guarding the compatible and that the block is powered. The
    /// MXWRAP and POWER_CTRL sub-blocks are fixed offsets inside the core.
    static func windows(_ adt: ADT, _ armIO: ADT.Node, port: Int) -> Windows? {
        guard let node = phyNode(adt, armIO, port: port) else { return nil }
        // On t8152 reg[2] also spans dart-usb<n>: POWER_CTRL's offset is the
        // DART there. Only the layout this sequence was written for.
        guard USB.ports().first(where: { $0.index == port })?.layout?.hasACIOCore == true else { return nil }
        if let pm = Platform.pmgr, pm.isPowered(adt, node) == false { return nil }
        // reg[0] is the USB2 PHY (m1n1 usb.c); reg[1] is a shared block that
        // usb-drd also lists as its reg[4], not the PHY.
        guard let (core, _) = adt.reg(node, index: 2), let (u2, _) = adt.reg(node, index: 0) else { return nil }
        let acioTop = adt.resolve(core, through: armIO)
        return Windows(acioTop: acioTop,
                       cfg: acioTop &+ cfgOffset,
                       mxwrapCPU: acioTop &+ mxwrapOffset,
                       usb2phy: adt.resolve(u2, through: armIO))
    }

    private static func phyNode(_ adt: ADT, _ armIO: ADT.Node, port: Int) -> ADT.Node? {
        var found: ADT.Node? = nil
        adt.forEachChild(armIO) { child in
            let name = adt.name(of: child)
            guard hasPrefix(name, "atc-phy"), trailingDigit(name) == UInt8(port) else { return true }
            found = child
            return false
        }
        return found
    }

    private static func hasPrefix(_ name: UnsafeBufferPointer<UInt8>, _ prefix: StaticString) -> Bool {
        prefix.withUTF8Buffer { p in
            guard name.count >= p.count else { return false }
            for i in 0..<p.count where name[i] != p[i] { return false }
            return true
        }
    }

    private static func trailingDigit(_ name: UnsafeBufferPointer<UInt8>) -> UInt8 {
        var n = name.count
        while n > 0, name[n - 1] == 0 { n -= 1 }
        guard n > 0 else { return 0xff }
        let c = name[n - 1]
        return c >= UInt8(ascii: "0") && c <= UInt8(ascii: "9") ? c - UInt8(ascii: "0") : 0xff
    }

    // MARK: - the three parts

    /// A. Wake: sleep_sml/big handshake, drop clamp, AHB clock, APB reset.
    static func partA(_ w: Windows, verbose: Bool) -> Bool {
        if verbose { Console.write("  A wake  PDC0="); Console.writeHex(UInt64(load(w.cfg + pdc0)), digits: 8)
                     Console.write(" PDC1="); Console.writeHex(UInt64(load(w.cfg + pdc1)), digits: 8); Console.putByte(0x0a) }
        setBits(w.cfg + pdc0, sleepSmlIn); Timer.delay(microseconds: 10)
        guard waitBit(w.cfg + pdc1, sleepSmlOut, set: true, microseconds: 5000) else {
            if verbose { Console.writeLine("  A: SLEEP_B_SML_OUT never set") }; return false }
        setBits(w.cfg + pdc0, sleepBigIn); Timer.delay(microseconds: 10)
        guard waitBit(w.cfg + pdc1, sleepBigOut, set: true, microseconds: 5000) else {
            if verbose { Console.writeLine("  A: SLEEP_B_BIG_OUT never set") }; return false }
        clearBits(w.cfg + pdc0, clampEn); Timer.delay(microseconds: 10)
        store(w.cfg + ahbClkReq, 0)
        guard waitBit(w.cfg + pdc1, ahbClkAck, set: false, microseconds: 5000) else {
            if verbose { Console.writeLine("  A: AHB_CLK_ACK never cleared") }; return false }
        setBits(w.cfg + pdc0, apbResetN); Timer.delay(microseconds: 100)
        if verbose { Console.write("  A done  PDC0="); Console.writeHex(UInt64(load(w.cfg + pdc0)), digits: 8)
                     Console.write(" PDC1="); Console.writeHex(UInt64(load(w.cfg + pdc1)), digits: 8); Console.putByte(0x0a) }
        return true
    }

    /// B. slpctrl_init: CMN override off, then per lane the RX-A up + TX-A
    /// override off. Bits are the t6041 driver's; end-state is checked, not
    /// required (the CIO xbar/tunable steps are skipped — USB2 host only).
    static func partB(_ w: Windows, verbose: Bool) {
        clearBits(w.acioTop + cfg0Top, 0x2a)
        for l in UInt32(0)..<2 {
            setBits(w.acioTop + cfg1Top, 0x10 << l)
            setBits(w.acioTop + cfg1Top, 0x40 << l)
            setBits(w.acioTop + cfg1Top, 0x01 << l)
            setBits(w.acioTop + cfg1Top, 0x04 << l)
            setBits(w.acioTop + cfg0Top, 0x400 << l)
            setBits(w.acioTop + cfg0Top, 0x1000 << l)
            setBits(w.acioTop + cfg0Top, 0x40 << l)
            setBits(w.acioTop + cfg0Top, 0x100 << l)
            clearBits(w.acioTop + cfg0Top, 0x4000 << l)
            setBits(w.acioTop + cfg0Top, 0x10000 << l)
            clearBits(w.acioTop + cfgSlpCtrl, 0x40 << l)
            clearBits(w.acioTop + cfgSlpCtrl, 0x04 << l)
            clearBits(w.acioTop + cfgSlpCtrl, 0x400 << l)
        }
        if verbose {
            Console.write("  B slpctrl CFG0="); Console.writeHex(UInt64(load(w.acioTop + cfg0Top)), digits: 8)
            Console.write(" CFG1="); Console.writeHex(UInt64(load(w.acioTop + cfg1Top)), digits: 8)
            Console.write(" SLP="); Console.writeHex(UInt64(load(w.acioTop + cfgSlpCtrl)), digits: 8)
            Console.writeLine("  (expect 0x11833fd0 / 0xff / 0x15540300)")
        }
    }

    /// C. Start the PHY UC, boot RTKit (best-effort), wait for the firmware to
    /// load its tunables, then release the PHY reset.
    static func partC(_ w: Windows, verbose: Bool) -> Bool {
        Timer.delay(microseconds: 20)
        setBits(w.mxwrapCPU + mxIdleCtrl, 1)
        Timer.delay(microseconds: 10)
        store(w.mxwrapCPU + mxCpuCtrl, mxCpuRun)
        Timer.delay(microseconds: 5000)

        let asc = ASC(cpuBase: UInt(w.mxwrapCPU))
        let rk = RTKit(asc: asc, name: "acio-phy", usesDeviceMemory: true, verbose: verbose)
        _ = rk.boot(externallyStarted: true)          // best-effort; UC_TNBL_DONE is the gate

        var done = false
        for _ in 0..<1000 {
            if load(w.acioTop + ucCtrlReg) & ucTnblDone != 0 { done = true; break }
            _ = rk.service()
            Timer.delay(microseconds: 1000)
        }
        if verbose { Console.write("  C UC_CTRL="); Console.writeHex(UInt64(load(w.acioTop + ucCtrlReg)), digits: 8)
                     Console.writeLine(done ? "  (UC_TNBL_DONE)" : "  (UC_TNBL_DONE NOT set)") }
        guard done else { return false }

        setBits(w.cfg + pdc0, acioResetN); Timer.delay(microseconds: 100)
        if verbose { Console.write("  C done  PDC0="); Console.writeHex(UInt64(load(w.cfg + pdc0)), digits: 8); Console.putByte(0x0a) }
        return true
    }

    // MARK: - drivers

    /// Bring one port's ATC PHY all the way up. Prints the resolved windows so
    /// the derived MXWRAP address can be confirmed on the first run.
    @discardableResult
    static func bringUp(port: Int, verbose: Bool = false) -> Bool {
        guard let adt = Platform.adt, let armIO = Platform.armIO else { return false }
        guard let w = windows(adt, armIO, port: port) else { return false }
        if verbose {
            Console.write("atc-phy"); Console.writeDecimal(UInt64(port))
            note(w.acioTop, "  top="); note(w.cfg, " cfg="); note(w.mxwrapCPU, " mxwrap=")
            note(w.usb2phy, " usb2phy="); Console.putByte(0x0a)
        }
        guard partA(w, verbose: verbose) else { return false }
        partB(w, verbose: verbose)
        return partC(w, verbose: verbose)
    }

    /// Every ATC PHY port present. No-op (0) without an Apple tree or on a SoC
    /// with no such PHY (the M1, QEMU), so the pre-jump path stays safe there.
    @discardableResult
    static func bringUpAll() -> Int {
        guard Platform.adt != nil, Platform.armIO != nil else { return 0 }
        var up = 0
        for port in 0..<2 where bringUp(port: port) { up += 1 }
        return up
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Power the USB-C fabric and bring a port up as a USB2 host, before handing
// the machine off.
//
// Neither U-Boot's nor the kernel's dwc3 / atcphy / dart drivers power their
// own PMGR domains: they read the blocks expecting the firmware to have turned
// them on — the same contract as `PCIe.bringUp`. On t8142 polar-boot left the
// USB fabric clock-gated, so U-Boot's `starting USB` took a synchronous
// external abort on dart-usb0 (0x402f00000) the instant it read the DART
// (`ESR 0x96000410`, DFSC 0x10). Powering the ATC PHYs, the USB DARTs and the
// DRD (dwc3) controllers fixes it.
//
// `bringUp` adds what power alone does not: the USB2 PHY in *host* mode, the
// DWC3 configured and reset as a host, VBUS on the connector, and the xHCI out
// of reset. It follows the order macOS's `AppleT8103TypeCPhy::configureUSB2`
// uses, which is not m1n1's — m1n1's sequence is a device-mode gadget on an M1,
// and three of its steps are wrong here:
//
//   * CTL. Nobody asserts `APB_RESETN` (bit 2), so the PHY's APB side stays in
//     reset. Apple writes it explicitly, between releasing the PHY resets and
//     ungating the clocks.
//   * Order. The mode goes in last, after the clocks are up, because that is
//     when Apple checks the UTMI clock actually ticked ("utmi_phy_clk failed to
//     start" in their diagnostics).
//
// What is *not* here, deliberately: the ACIOPHY core. macOS's `configureUSB2`
// touches only the `AUSBC_CFG_USB2PHY_BLK` and `AUSBC_CORE_EVT_BLK` registers
// and never an `ACIOPHY_*` one, and m1n1's gadget runs with that core clamped.
// The core is the USB3/DisplayPort path; see `ATCPHY.swift`.

import _Volatile

enum USB {
    /// Power every USB-C node a payload's drivers will touch — `atc-phy*`,
    /// `dart-usb*`, `usb-drd*` — via each node's `clock-gates`. Returns how
    /// many were powered. Nodes are matched by name so the same code serves
    /// whatever port count a SoC has (the J813 has two, a Studio has more).
    @discardableResult
    static func powerFabric() -> Int {
        guard let adt = Platform.adt, let armIO = Platform.armIO, let pmgr = Platform.pmgr else { return 0 }
        var powered = 0
        // pmgr2 (t8152) names its domains per ATC instance, not per node, so
        // a node-name match finds nothing: power each port's ATC domains.
        if pmgr.byName {
            for port in ports() {
                forEachDomain(pmgr, atc: atcInstance(core: port.core)) { at in
                    let ok = pmgr.setPower(ofDevice: at, on: true)
                    if ok { powered += 1 }
                    Console.write("  usb power "); Console.write(pmgr.name(at))
                    if let a = pmgr.address(ofDevice: at), let v = pmgr.status(ofDevice: at) {
                        Console.write("  ps "); Console.writeHex(a, digits: 10)
                        Console.write(" = "); Console.writeHex(UInt64(v), digits: 8)
                    } else {
                        Console.write("  (virtual)")
                    }
                    switch pmgr.isReachable(ofDevice: at) {
                    case .some(true): Console.write("  reachable")
                    case .some(false): Console.write("  NOT reachable")
                    case nil: Console.write("  reachability unknown")
                    }
                    Console.writeLine(ok ? "" : "  (did not answer)")
                }
            }
            return powered
        }
        adt.forEachChild(armIO) { child in
            let name = adt.name(of: child)
            guard hasPrefix(name, "usb-drd") || hasPrefix(name, "dart-usb") || hasPrefix(name, "atc-phy")
            else { return true }
            if pmgr.setPower(adt, child, on: true) {
                powered += 1
                Console.write("  usb power "); writeName(name); Console.putByte(0x0a)
            }
            return true
        }
        return powered
    }

    /// The physical ATC instance a port sits on, from its ACIOPHY_TOP address
    /// (`core`): ATC0 at 0x380000000, then ATC1..3 at 0x400000000 + (n-1)*0x8000000.
    /// The `usb-drd<d>`/`atc-phy<d>` node digit does NOT match this — the ADT
    /// labels do not track the physical ATC (see the j313/j813 port order) — so
    /// the pmgr2 domain (ATC<n>_USB) is keyed off the address, not the digit.
    static func atcInstance(core: UInt64) -> Int {
        core >= 0x4_0000_0000 ? 1 + Int((core - 0x4_0000_0000) / 0x800_0000) : 0
    }

    /// The pmgr2 table entries a port's USB side hangs off, in power-on order,
    /// for physical ATC instance `atc`.
    private static func forEachDomain(_ pmgr: PMGR, atc: Int, _ body: (Int) -> Void) {
        for template in USBLayout.pmgr2Domains {
            let name = USBLayout.domainName(template, port: atc)
            let at = name.withUnsafeBufferPointer { pmgr.index(ofName: $0) }
            if let at { body(at) }
        }
    }

    /// Is a port's USB side on? Its ATC domains under pmgr2, its nodes'
    /// `clock-gates` otherwise.
    private static func isPowered(_ pmgr: PMGR, _ adt: ADT, drd: ADT.Node, phy: ADT.Node, atc: Int) -> Bool {
        guard pmgr.byName else {
            return (pmgr.isPowered(adt, drd) ?? false) && (pmgr.isPowered(adt, phy) ?? false)
        }
        var seen = false, allOn = true
        forEachDomain(pmgr, atc: atc) { at in
            seen = true
            // ATC<n>_COMMON (the ACIO/CIO/DP block) reads 0x300 and its
            // reachability is unknown even when the USB path (USB, USB_AON) is
            // fully on; a USB2 port does not need it. Only an explicit "off"
            // (false) blocks; unknown (nil) does not.
            if pmgr.isReachable(ofDevice: at) == false { allOn = false }
        }
        return seen && allOn
    }

    private static func hasPrefix(_ name: UnsafeBufferPointer<UInt8>, _ prefix: StaticString) -> Bool {
        prefix.withUTF8Buffer { p in
            guard name.count >= p.count else { return false }
            for i in 0..<p.count where name[i] != p[i] { return false }
            return true
        }
    }

    private static func writeName(_ name: UnsafeBufferPointer<UInt8>) {
        var n = name.count
        while n > 0, name[n - 1] == 0 { n -= 1 }        // ADT names carry a NUL
        Console.write(UnsafeBufferPointer(start: name.baseAddress, count: n))
    }

    // MARK: - registers

    // The USB2 PHY window, `atc-phy` reg[0] (m1n1 `usb_drd_get_regs`; FreeBSD
    // `apple_atcphy.c` names the bits).
    private static let usb2CTL: UInt64 = 0x00             // USB2PHY_USBCTL
    private static let usb2CTLHost: UInt32 = 0x0000_0102  // what a working host port reads
    private static let usb2CTLDevice: UInt32 = 0x0000_0002
    private static let usb2Reset: UInt64 = 0x04           // USB2PHY_CTL
    private static let usb2ResetReset: UInt32 = 1 << 0
    private static let usb2ResetPortReset: UInt32 = 1 << 1
    private static let usb2ResetAPBResetN: UInt32 = 1 << 2
    private static let usb2ResetSIDDQ: UInt32 = 1 << 3
    private static let usb2Sig: UInt64 = 0x08             // USB2PHY_SIG
    /// VBUSDET_FORCE_VAL|EN, VBUSVLDEXT_FORCE_VAL|EN. The mode field is
    /// SIG[14:12] and comes from the tree (`tunable_USB2PHY_HOST`), not from
    /// here — on this generation the M1's bits 16/20/22/23 are status: the
    /// same code reads 0x01c0 in the upper half on a port with nothing
    /// attached and 0x00d0 on one with a device, in the same run.
    private static let usb2SigVBUSForce: UInt32 = 0xf
    private static let usb2SigVBUSMask: UInt32 = 0xffff   // never write the status half
    private static let usb2Misctune: UInt64 = 0x1c        // USB2PHY_MISCTUNE
    /// m1n1's literal, and the gate bits it clears are load-bearing: FreeBSD
    /// calls bits 30 and 29 `REFCLK_GATE_OFF` and `APBCLK_GATE_OFF`, which
    /// reads like "gating is off" but is the verb — **set means the clock is
    /// gated off**. iBoot leaves them set (0x608c0813) because it leaves the
    /// PHY in SIDDQ. Measured on the J813: with them set, `DCTL.CSFTRST` never
    /// clears; clear them and it clears at once. Writing the literal is right.
    private static let usb2MisctuneValue: UInt32 = 0x008c_0813
    private static let usb2MisctuneGated: UInt32 = (1 << 30) | (1 << 29)

    // pipehandler, `usb-drd` reg[3]
    private static let pipeMuxCtrl: UInt64 = 0x0c
    private static let pipeMuxDummy: UInt32 = 0x22        // SuperSpeed → dummy PHY
    private static let pipeAonGen: UInt64 = 0x1c
    private static let pipeDwc3ResetN: UInt32 = 0x01      // releases the dwc3 core
    private static let pipeNonsel: UInt64 = 0x20
    private static let pipeNonselValue: UInt32 = 0x9332

    // DWC3, inside `usb-drd` reg[0] (m1n1 `usb_dwc3_regs.h`).
    private static let dwc3Global: UInt64 = 0xc100
    private static let dwc3GCTL: UInt64 = 0xc110
    private static let dwc3GSTS: UInt64 = 0xc118
    private static let dwc3GSNPSID: UInt64 = 0xc120
    private static let dwc3GUSB2PHYCFG: UInt64 = 0xc200
    private static let dwc3GUSB3PIPECTL: UInt64 = 0xc2c0
    private static let dwc3DCTL: UInt64 = 0xc704
    private static let gctlPortCapMask: UInt32 = 3 << 12  // PRTCAPDIR: 1 host, 2 device
    private static let gctlCoreSoftReset: UInt32 = 1 << 11
    private static let phySoftReset: UInt32 = 1 << 31
    private static let dctlCoreSoftReset: UInt32 = 1 << 30

    // xHCI, at the base of `usb-drd` reg[0].
    private static let xhciHCSPARAMS1: UInt64 = 0x04
    private static let xhciHCCPARAMS1: UInt64 = 0x10
    private static let xhciUSBCMD: UInt64 = 0x00
    private static let xhciUSBSTS: UInt64 = 0x04
    private static let xhciPORTSC: UInt64 = 0x400
    private static let usbcmdRun: UInt32 = 1 << 0         // R/S
    private static let usbcmdReset: UInt32 = 1 << 1       // HCRST
    private static let usbstsCNR: UInt32 = 1 << 11        // controller not ready
    private static let portscPP: UInt32 = 1 << 9
    private static let portscRW1C: UInt32 = 0x00fe_0002   // CSC..CEC, PED: never write back as 1
    private static let corePowerCtrl: UInt64 = 0x20000

    private static func reg32(_ a: UInt64) -> VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: UInt(a)) }
    private static func load32(_ a: UInt64) -> UInt32 { reg32(a).load() }
    private static func store32(_ a: UInt64, _ v: UInt32) { reg32(a).store(v) }
    private static func setBits32(_ a: UInt64, _ bits: UInt32) { let r = reg32(a); r.store(r.load() | bits) }
    private static func clear32(_ a: UInt64, _ bits: UInt32) { let r = reg32(a); r.store(r.load() & ~bits) }
    /// Poll a bit to a value; false on timeout.
    private static func waitBit(_ a: UInt64, _ mask: UInt32, set: Bool, microseconds us: UInt64) -> Bool {
        let want: UInt32 = set ? mask : 0
        var waited: UInt64 = 0
        while waited <= us {
            if load32(a) & mask == want { return true }
            Timer.delay(microseconds: 20); waited += 20
        }
        return load32(a) & mask == want
    }

    // MARK: - ports

    /// One USB-C port as the tree describes it, with its windows resolved.
    struct Port {
        let index: Int                 // the trailing digit of usb-drd<n>
        let drd: ADT.Node
        let phy: ADT.Node
        let dwc3: UInt64               // usb-drd reg[0]: the DWC3 core, xHCI at +0
        let pipe: UInt64               // usb-drd reg[3]: pipehandler
        let usb2phy: UInt64            // atc-phy reg[0]
        let core: UInt64               // atc-phy reg[2]: ACIOPHY_TOP; POWER_CTRL at +0x20000
        /// nil when the windows fit no known layout; nothing is poked then.
        let layout: USBLayout?
        let powered: Bool
        /// The ADT's 1-based connector number, which is what the PD
        /// controllers are numbered by. `usb-drd0` is port-number 1.
        let connector: UInt32
    }

    /// Every `usb-drd<n>` with its `atc-phy<n>`, in tree order.
    static func ports() -> [Port] {
        var found: [Port] = []
        guard let adt = Platform.adt, let armIO = Platform.armIO else { return found }
        adt.forEachChild(armIO) { child in
            let name = adt.name(of: child)
            guard hasPrefix(name, "usb-drd") else { return true }
            let digit = trailingDigit(name)
            guard digit != 0, let phy = atcNode(adt, armIO, digit: digit),
                  let dwc3 = adt.reg(child, index: 0).map({ adt.resolve($0.0, through: armIO) }),
                  let pipe = adt.reg(child, index: 3).map({ adt.resolve($0.0, through: armIO) }),
                  let usb2 = adt.reg(phy, index: 0).map({ adt.resolve($0.0, through: armIO) }),
                  let core = adt.reg(phy, index: 2).map({ adt.resolve($0.0, through: armIO) })
            else { return true }
            let index = Int(digit - UInt8(ascii: "0"))
            let powered = Platform.pmgr.map { isPowered($0, adt, drd: child, phy: phy, atc: atcInstance(core: core)) } ?? false
            let connector = adt.property(child, "port-number")?.u32(at: 0) ?? 0
            found.append(Port(index: index, drd: child, phy: phy,
                              dwc3: dwc3, pipe: pipe, usb2phy: usb2, core: core,
                              layout: USBLayout.classify(dwc3: dwc3, usb2phy: usb2, pipe: pipe),
                              powered: powered, connector: connector))
            return true
        }
        return found
    }

    private static func atcNode(_ adt: ADT, _ armIO: ADT.Node, digit: UInt8) -> ADT.Node? {
        var result: ADT.Node? = nil
        adt.forEachChild(armIO) { child in
            let name = adt.name(of: child)
            guard hasPrefix(name, "atc-phy"), trailingDigit(name) == digit else { return true }
            result = child; return false
        }
        return result
    }

    /// The trailing character of an ADT node name, as its ASCII byte.
    private static func trailingDigit(_ name: UnsafeBufferPointer<UInt8>) -> UInt8 {
        var n = name.count
        while n > 0, name[n - 1] == 0 { n -= 1 }
        return n > 0 ? name[n - 1] : 0
    }

    /// The xHCI operational registers: the capability block says how far in.
    private static func xhciOperational(_ p: Port) -> UInt64 { p.dwc3 + UInt64(load32(p.dwc3) & 0xff) }

    // MARK: - status

    private static func field(_ label: StaticString, _ v: UInt32) {
        Console.write(label); Console.writeHex(UInt64(v), digits: 8)
    }

    private static func portscLine(_ n: Int, _ sc: UInt32) {
        Console.write("  portsc"); Console.writeDecimal(UInt64(n)); Console.write("  ")
        Console.writeHex(UInt64(sc), digits: 8)
        Console.write(sc & 1 != 0 ? "  CCS=1" : "  CCS=0")
        Console.write(sc & 2 != 0 ? " PED=1" : " PED=0")
        Console.write(sc & portscPP != 0 ? " PP=1" : " PP=0")
        Console.write(" PLS="); Console.writeDecimal(UInt64((sc >> 5) & 0xf))
        Console.write(" speed="); Console.writeDecimal(UInt64((sc >> 10) & 0xf))
        Console.putByte(0x0a)
    }

    /// Everything about a port that a register can say, read-only. Reading an
    /// unpowered block hangs, so an unpowered port prints that and nothing else.
    static func status(_ p: Port) {
        Console.write("usb-drd"); Console.writeDecimal(UInt64(p.index))
        Console.write(" (connector "); Console.writeDecimal(UInt64(p.connector)); Console.write(")")
        Console.write("  dwc3="); Console.writeHex(p.dwc3, digits: 9)
        Console.write(" usb2phy="); Console.writeHex(p.usb2phy, digits: 9)
        Console.write(" pipe="); Console.writeHex(p.pipe, digits: 9)
        Console.write(" core="); Console.writeHex(p.core, digits: 9)
        switch p.layout {
        case .atc: Console.write("  layout atc")
        case .compact: Console.write("  layout compact")
        case nil: Console.write("  layout UNKNOWN")
        }
        Console.writeLine(p.powered ? "  powered" : "  UNPOWERED (not read)")
        guard p.powered else { return }
        let ctl = load32(p.usb2phy + usb2Reset)
        let misctune = load32(p.usb2phy + usb2Misctune)
        Console.write("  usb2phy  "); field("usbctl=", load32(p.usb2phy + usb2CTL))
        field(" ctl=", ctl); field(" sig=", load32(p.usb2phy + usb2Sig))
        field(" +18=", load32(p.usb2phy + 0x18)); field(" misctune=", misctune)
        Console.putByte(0x0a)
        // The two things that were wrong for two days, said in words.
        Console.write("           apb_resetn=")
        Console.write(ctl & usb2ResetAPBResetN != 0 ? "released" : "HELD")
        Console.write("  clocks=")
        Console.write(misctune & usb2MisctuneGated != 0 ? "GATED OFF" : "running")
        Console.putByte(0x0a)
        Console.write("  pipe     "); field("mux=", load32(p.pipe + pipeMuxCtrl))
        field(" aon=", load32(p.pipe + pipeAonGen)); field(" nonsel=", load32(p.pipe + pipeNonsel))
        field(" +44=", load32(p.pipe + 0x44))
        Console.putByte(0x0a)
        Console.write("  core     "); field("pdc0=", load32(p.core + corePowerCtrl))
        field(" pdc1=", load32(p.core + corePowerCtrl + 4)); Console.putByte(0x0a)
        Console.write("  dwc3     "); field("gsnpsid=", load32(p.dwc3 + dwc3GSNPSID))
        let gctl = load32(p.dwc3 + dwc3GCTL)
        field(" gctl=", gctl)
        switch (gctl & gctlPortCapMask) >> 12 {
        case 1: Console.write(" (host)")
        case 2: Console.write(" (device)")
        default: Console.write(" (otg)")
        }
        field(" gsts=", load32(p.dwc3 + dwc3GSTS))
        field(" gusb2phycfg=", load32(p.dwc3 + dwc3GUSB2PHYCFG))
        Console.putByte(0x0a)
        let op = xhciOperational(p)
        Console.write("  xhci     "); field("usbcmd=", load32(op + xhciUSBCMD))
        let sts = load32(op + xhciUSBSTS)
        field(" usbsts=", sts)
        Console.write(sts & usbstsCNR != 0 ? "  CNR=1 (not ready)" : "  CNR=0")
        Console.putByte(0x0a)
        for n in 0..<portCount(p) {
            portscLine(n + 1, load32(op + xhciPORTSC + UInt64(n) * 0x10))
        }
    }

    /// How many root-hub ports the controller has (`HCSPARAMS1[31:24]`),
    /// clamped to something a loop can survive on a wild read.
    private static func portCount(_ p: Port) -> Int {
        let n = Int(load32(p.dwc3 + xhciHCSPARAMS1) >> 24)
        return n >= 1 && n <= 8 ? n : 2
    }

    // MARK: - which port is USB2

    /// Walk the xHCI extended capabilities and print the Supported Protocol
    /// list, which is the only authority on which root-hub port is USB2 and
    /// which is SuperSpeed. `PORTSC = 0x2a0` reads the same on both — it is
    /// the textbook "powered, nothing detected" value, not evidence of a
    /// SuperSpeed port, which is what two days of guessing assumed.
    ///
    /// Valid only with the DWC3 in host mode; says so rather than printing
    /// nonsense otherwise.
    static func protocols(_ p: Port) {
        guard p.powered else { Console.writeLine("usb probe: port is not powered"); return }
        let gctl = load32(p.dwc3 + dwc3GCTL)
        if (gctl & gctlPortCapMask) >> 12 != 1 {
            Console.writeLine("  note: PRTCAPDIR is not host; the xHCI registers below may be stale")
        }
        Console.write("  ports    "); Console.writeDecimal(UInt64(portCount(p)))
        Console.write("  caplength "); Console.writeHex(UInt64(load32(p.dwc3) & 0xff), digits: 2)
        Console.putByte(0x0a)
        let xecp = UInt64((load32(p.dwc3 + xhciHCCPARAMS1) >> 16) & 0xffff) * 4
        guard xecp != 0 else { Console.writeLine("  no extended capabilities"); return }
        var at = p.dwc3 + xecp
        for _ in 0..<32 {                       // a malformed list must not spin
            let head = load32(at)
            let id = head & 0xff
            let next = UInt64((head >> 8) & 0xff) * 4
            if id == 2 {
                let major = (head >> 24) & 0xff
                let minor = (head >> 16) & 0xff
                let name = load32(at + 4)
                let body = load32(at + 8)
                let first = body & 0xff
                let count = (body >> 8) & 0xff
                Console.write("  protocol USB ")
                Console.writeDecimal(UInt64(major)); Console.putByte(UInt8(ascii: "."))
                Console.writeDecimal(UInt64(minor >> 4))
                Console.write("  ports "); Console.writeDecimal(UInt64(first))
                if count > 1 {
                    Console.write(".."); Console.writeDecimal(UInt64(first + count - 1))
                }
                if name != 0x2042_5355 { Console.write("  (name is not \"USB \")") }
                Console.putByte(0x0a)
            }
            if next == 0 { break }
            at += next
        }
    }

    // MARK: - bring-up

    /// Apply one named tunable from the table at its window on this port.
    /// Returns false only when the table says the window is unresolved — a
    /// missing property is normal and silent.
    @discardableResult
    private static func tunable(_ adt: ADT, _ p: Port, _ name: StaticString, verbose: Bool) -> Bool {
        guard let entry = USBTunables.entry(named: staticBytes(name)) else { return true }
        guard case .reg(let index, let offset) = entry.window else {
            Console.write("    "); Console.write(name)
            Console.writeLine(": window unresolved, not applied (try `usb tunable`)")
            return false
        }
        let node = entry.owner == .phy ? p.phy : p.drd
        let base: UInt64
        switch (entry.owner, index) {
        case (.phy, 0): base = p.usb2phy &+ offset
        case (.phy, 2): base = p.core &+ offset
        case (.drd, 0): base = p.dwc3 &+ offset
        case (.drd, 3): base = p.pipe &+ offset
        default:
            // A window the Port does not carry: resolve it from the tree.
            guard let armIO = Platform.armIO,
                  let r = adt.reg(node, index: index) else { return false }
            base = adt.resolve(r.0, through: armIO) &+ offset
        }
        if verbose, adt.property(node, name) != nil {
            Console.write("    "); Console.write(name); Console.putByte(0x0a)
        }
        Tunables.apply(adt, node, entry, base: base, verbose: verbose)
        return true
    }

    private static func staticBytes(_ s: StaticString) -> UnsafeBufferPointer<UInt8> {
        UnsafeBufferPointer(start: s.utf8Start, count: s.utf8CodeUnitCount)
    }

    /// Bring one port up as a USB2 host (or device), in the order macOS uses.
    /// Every step reports, so a failure names the step rather than the result.
    @discardableResult
    static func bringUp(_ p: Port, host: Bool = true, verbose: Bool = true) -> Bool {
        guard let adt = Platform.adt else { return false }
        guard p.powered else {
            Console.write("usb: usb-drd"); Console.writeDecimal(UInt64(p.index))
            Console.writeLine(" is not powered"); return false
        }
        guard p.layout != nil else {
            Console.write("usb: usb-drd"); Console.writeDecimal(UInt64(p.index))
            Console.writeLine(": windows fit no known layout (USBLayout); not poking")
            return false
        }
        if verbose {
            Console.write("usb: bringing up usb-drd"); Console.writeDecimal(UInt64(p.index))
            Console.writeLine(host ? " as host" : " as device")
        }

        // 1. VBUS force bits. The upper half of SIG is status; leave it.
        let sig = reg32(p.usb2phy + usb2Sig)
        sig.store((sig.load() & ~usb2SigVBUSMask) | usb2SigVBUSForce)
        // 2. Hold the PHY: SIDDQ, then both resets.
        store32(p.usb2phy + usb2Reset, usb2ResetSIDDQ | usb2ResetReset | usb2ResetPortReset)
        Timer.delay(microseconds: 10)
        // 3. Release them and let the APB side out of reset — the step nobody
        //    else does, and iBoot leaves it held (CTL reads 0xb).
        clear32(p.usb2phy + usb2Reset, usb2ResetReset)
        clear32(p.usb2phy + usb2Reset, usb2ResetPortReset)
        clear32(p.usb2phy + usb2Reset, usb2ResetSIDDQ)
        setBits32(p.usb2phy + usb2Reset, usb2ResetAPBResetN)
        // 4. Tuning, which also ungates the reference and APB clocks — the
        //    whole PHY hangs off them and iBoot leaves them gated.
        store32(p.usb2phy + usb2Misctune, usb2MisctuneValue)
        if verbose {
            Console.write("  phy      ctl="); Console.writeHex(UInt64(load32(p.usb2phy + usb2Reset)), digits: 8)
            Console.write(" misctune="); Console.writeHex(UInt64(load32(p.usb2phy + usb2Misctune)), digits: 8)
            Console.putByte(0x0a)
        }
        // 5. The tree's own recipe: defaults, then the mode. On this
        //    generation `tunable_USB2PHY_HOST` (SIG[14:12] = 7) is the only
        //    thing that selects host; the M1 host bits cannot be written.
        if verbose { Console.writeLine("  tunables (usb2 phy)") }
        tunable(adt, p, "tunable_USB2PHY_DFLT", verbose: verbose)
        tunable(adt, p, host ? "tunable_USB2PHY_HOST" : "tunable_USB2PHY_DEV", verbose: verbose)
        // 6. The mode register goes in last, as Apple does it.
        store32(p.usb2phy + usb2CTL, host ? usb2CTLHost : usb2CTLDevice)

        // 7. Pipehandler: SuperSpeed parked on the dummy PHY so the core has a
        //    clock, the core out of reset, plus the tree's +0x44 bit.
        store32(p.pipe + pipeMuxCtrl, pipeMuxDummy)
        store32(p.pipe + pipeAonGen, pipeDwc3ResetN)
        store32(p.pipe + pipeNonsel, pipeNonselValue)
        if verbose { Console.writeLine("  tunables (pipehandler)") }
        tunable(adt, p, "tunable_PIPE_HANDLER_DEFAULT", verbose: verbose)

        // 8. The DWC3 core and PHY soft reset, with the poll m1n1 does and we
        //    did not. `DCTL.CSFTRST` only clears once the PHY clocks run, so
        //    it doubles as a UTMI-clock check. Apple's own check is an event
        //    counter at atc-phy reg[1] (+0x00 arm, +0x20 count), not yet
        //    wired in because its offset has not been measured on hardware.
        setBits32(p.dwc3 + dwc3DCTL, dctlCoreSoftReset)
        let clocked = waitBit(p.dwc3 + dwc3DCTL, dctlCoreSoftReset, set: false, microseconds: 100_000)
        if verbose {
            Console.write("  dwc3     CSFTRST ")
            Console.writeLine(clocked ? "cleared (PHY clocks run)" : "STUCK (PHY has no clock)")
        }
        setBits32(p.dwc3 + dwc3GCTL, gctlCoreSoftReset)
        setBits32(p.dwc3 + dwc3GUSB3PIPECTL, phySoftReset)
        setBits32(p.dwc3 + dwc3GUSB2PHYCFG, phySoftReset)
        Timer.delay(microseconds: 100_000)
        clear32(p.dwc3 + dwc3GUSB3PIPECTL, phySoftReset)
        clear32(p.dwc3 + dwc3GUSB2PHYCFG, phySoftReset)
        Timer.delay(microseconds: 100_000)
        clear32(p.dwc3 + dwc3GCTL, gctlCoreSoftReset)
        Timer.delay(microseconds: 10_000)

        // 9. The tree's DWC3 globals, then the port capability direction.
        if verbose { Console.writeLine("  tunables (dwc3 globals)") }
        tunable(adt, p, "tunable_DRD_USB31_GBL_DEFAULT", verbose: verbose)
        if host { tunable(adt, p, "tunable_DRD_USB31_GBL_HOST", verbose: verbose) }
        let gctl = reg32(p.dwc3 + dwc3GCTL)
        gctl.store((gctl.load() & ~gctlPortCapMask) | ((host ? 1 : 2) << 12))

        guard host else { return clocked }

        // 10. VBUS and the data role on the connector, then the xHCI.
        USBPD.enableVBUS(connector: p.connector, verbose: verbose)
        // 11. xHCI reset, and wait for the controller to say it is ready.
        let op = xhciOperational(p)
        setBits32(op + xhciUSBCMD, usbcmdReset)
        let reset = waitBit(op + xhciUSBCMD, usbcmdReset, set: false, microseconds: 200_000)
        let ready = waitBit(op + xhciUSBSTS, usbstsCNR, set: false, microseconds: 200_000)
        if verbose {
            Console.write("  xhci     HCRST ")
            Console.write(reset ? "cleared" : "STUCK")
            Console.write(", CNR ")
            Console.writeLine(ready ? "clear (ready)" : "STUCK (not ready)")
        }
        // Port power on every root-hub port, status bits left alone.
        for n in 0..<portCount(p) {
            let sc = reg32(op + xhciPORTSC + UInt64(n) * 0x10)
            sc.store((sc.load() & ~portscRW1C) | portscPP)
        }
        // Run the controller, so the root-hub port state machines actually
        // sample the lines. Nothing here consumes events — the payload's
        // driver resets and reconfigures all of this — but a halted
        // controller is not a fair test of whether a device is there.
        setBits32(op + xhciUSBCMD, usbcmdRun)
        return clocked && reset && ready
    }

    /// Bring a port up and then watch for a device for `seconds`.
    @discardableResult
    static func hostMode(_ p: Port, seconds: UInt64) -> Bool {
        guard bringUp(p, host: true, verbose: true) || true else { return false }
        return watch(p, seconds: seconds)
    }

    /// Poll the registers a plug event moves and print only what changed, so a
    /// human plugging a cable in can see which layer noticed: the PD
    /// controller (role), the PHY (the status half of SIG), or the xHCI (CCS).
    /// Returns true if a device appeared.
    @discardableResult
    static func watch(_ p: Port, seconds: UInt64) -> Bool {
        guard p.powered else { Console.writeLine("usb watch: port is not powered"); return false }
        let op = xhciOperational(p)
        var lastSC: UInt32 = ~0, lastSig: UInt32 = ~0, lastSts: UInt32 = ~0
        var lastPD: UInt32 = ~0
        var elapsed: UInt64 = 0
        let limit = seconds * 1_000_000
        var connected = false
        Console.writeLine("  watching portsc1 / sig / usbsts / pd status (changes only)")
        while true {
            let sc = load32(op + xhciPORTSC)
            let sg = load32(p.usb2phy + usb2Sig)
            let st = load32(op + xhciUSBSTS)
            let pd = USBPD.status(connector: p.connector) ?? 0
            if sc != lastSC || sg != lastSig || st != lastSts || pd != lastPD {
                Console.write("  t="); Console.writeDecimal(elapsed / 1000); Console.write("ms")
                if sc != lastSC { field("  portsc1=", sc) }
                if sg != lastSig { field("  sig=", sg) }
                if st != lastSts { field("  usbsts=", st) }
                if pd != lastPD {
                    field("  pd=", pd)
                    Console.write(pd & 1 != 0 ? " plug" : " empty")
                    Console.write(pd & (1 << 5) != 0 ? " source" : " sink")
                    Console.write(pd & (1 << 6) != 0 ? " DFP" : " UFP")
                }
                Console.putByte(0x0a)
                lastSC = sc; lastSig = sg; lastSts = st; lastPD = pd
            }
            if sc & 1 != 0 { connected = true; break }
            if elapsed >= limit { break }
            Timer.delay(microseconds: 20_000); elapsed += 20_000
        }
        Console.writeLine(connected ? "  usb: device present on port 1" : "  usb: no device seen")
        return connected
    }

    // MARK: - the pre-jump path

    /// Bring every port up as a host before handing the machine over, so the
    /// payload's dwc3 driver finds a configured controller. Returns how many.
    @discardableResult
    static func bringUpPHY() -> Int {
        var up = 0
        for p in ports() where p.powered {
            if bringUp(p, host: true, verbose: false) { up += 1 }
            Console.write("  usb2 phy up (host) usb-drd"); Console.writeDecimal(UInt64(p.index))
            Console.write("  sig="); Console.writeHex(UInt64(load32(p.usb2phy + usb2Sig)), digits: 8)
            Console.write(" ctl="); Console.writeHex(UInt64(load32(p.usb2phy + usb2Reset)), digits: 8)
            Console.write(" misctune="); Console.writeHex(UInt64(load32(p.usb2phy + usb2Misctune)), digits: 8)
            Console.putByte(0x0a)
        }
        return up
    }
}

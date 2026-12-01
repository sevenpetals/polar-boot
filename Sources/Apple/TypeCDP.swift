// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// USB-C DisplayPort alt mode on the M6, the live side: the PD controller's
// verdict, the power the ATC and the DISPEXT need, the Type-C PHY in DP
// mode, and the PHY work behind the dptx-port firmware's link-training calls
// (Activate, SetLinkRate, Will/DidChangeLinkConfig). The sequences are
// TypeCDPLayout's, host-tested; this file walks them over the registers.
//
// Everything here reads or writes blocks whose power state decides whether a
// read returns or hangs the machine, so the order is the safety: PS words
// (always safe to read) first, then the PHY only once its power is on and
// +0x60000 does not read all-ones.
//
// Type-C DisplayPort alt-mode PHY bring-up and tunable application; verified on M6
// on 2026-10-09.

import _Volatile

final class TypeCDP {
    let port: TypeCDPPort
    /// The plug orientation, from DATA_STATUS when the PHY was brought up.
    private(set) var flipped = false
    private(set) var rate: UInt32 = 0
    private(set) var phyUp = false
    private(set) var linked = false
    var tracing = true
    /// Experiment: clear TX_DP_CTRL0 bits 0, 7 and 10 after initDPTX. They
    /// read set on the M6 (0x8249d at HBR) where the baseline table expects
    /// `rate << 19 | 0x201c`; nothing says what they are.
    var clearCtrlBits = false
    /// Log every PHY / dpxbar write as `+off old -> new`, in FreeBSD's
    /// alt_dptx=2 format, to diff the two sequences line by line.
    var traceWrites = false

    private func traceWrite(_ base: UInt64, _ o: UInt32, _ old: UInt32, _ new: UInt32) {
        Console.write(base == port.dpxbar ? "atc-w: dpxbar +" : "atc-w: phy +")
        Console.writeHex(UInt64(o), digits: 5); Console.write(" "); Console.writeHex(UInt64(old), digits: 8)
        Console.write(" -> "); Console.writeHex(UInt64(new), digits: 8); Console.putByte(0x0a)
    }
    /// Experiment: also set the PMGR ATC DP clock source per link rate on
    /// SetLinkRate, as the Thunderbolt path does (FreeBSD's alt_clksrc,
    /// off by default there; the handoff value is 0x80100000, sel 0).
    var setClockSource = false

    init(port: TypeCDPPort) { self.port = port }

    private static func reg(_ a: UInt64) -> VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: UInt(a)) }
    private static func read(_ a: UInt64) -> UInt32 { reg(a).load() }
    /// A 32-bit volatile read for callers without `_Volatile` (the monitor's md32).
    static func read32(_ a: UInt64) -> UInt32 { reg(a).load() }
    private static func write(_ a: UInt64, _ v: UInt32) { reg(a).store(v) }

    private func say(_ s: StaticString) {
        Console.write("typec "); Console.writeDecimal(UInt64(port.receptacle)); Console.write(": "); Console.write(s)
    }
    private func hex(_ v: UInt64, _ d: Int = 8) { Console.writeHex(v, digits: d) }

    // MARK: - the PD controller

    /// Wake the SN2012 to S0 and wait for it to report DP entered and HPD
    /// high — twice, ~1 s apart, as m6-displayd does (it enters alt mode on
    /// its own ~20 s after power-on). The DATA_STATUS that settled, or nil.
    func waitForDisplay(timeoutMilliseconds: UInt64 = 30_000) -> TypeCDataStatus? {
        guard USBPD.hasController(usid: port.pdUSID) else {
            say("no PD controller at usid "); hex(UInt64(port.pdUSID), 2); Console.putByte(0x0a); return nil
        }
        if !USBPD.wakeToS0(usid: port.pdUSID, verbose: tracing) { say("SSPS S0 not confirmed\n") }
        let deadline = Timer.now &+ Timer.ticks(milliseconds: timeoutMilliseconds)
        var seen: TypeCDataStatus? = nil
        var lastRaw: UInt32 = 0xffff_ffff
        while Timer.now < deadline {
            if let s = USBPD.dpStatus(usid: port.pdUSID) {
                if s.data.raw != lastRaw && tracing {
                    say("STATUS "); hex(UInt64(s.status.raw)); Console.write(" DATA_STATUS "); hex(UInt64(s.data.raw))
                    if s.status.raOnly { Console.write(" (Ra only: e-marked cable, no sink — try a plain C-C cable)") }
                    if s.data.dpAltMode { Console.write(" DP") }
                    if s.data.hpd { Console.write(" HPD") }
                    if s.data.flipped { Console.write(" flipped") }
                    if s.data.thunderbolt || s.data.usb4 { Console.write(" (Thunderbolt/USB4: not alt mode)") }
                    Console.putByte(0x0a)
                    lastRaw = s.data.raw
                }
                if s.data.displayReady {
                    if let prev = seen, prev.displayReady, prev.flipped == s.data.flipped {
                        if s.data.twoLaneDP { say("USB3 + 2-lane DP is not implemented, only 4-lane\n"); return nil }
                        return s.data
                    }
                    seen = s.data
                } else {
                    seen = nil
                }
            }
            Timer.delay(microseconds: 1_000_000)
        }
        say("no DP + HPD from the PD controller\n")
        return nil
    }

    // MARK: - power

    /// The gates FreeBSD checks before touching a DCPEXT: read-only.
    func gatesOn() -> Bool {
        for a in port.gatePS where !TypeCPowerWord.reachedOn(Self.read(a)) {
            say("power gate "); hex(a, 10); Console.write(" = "); hex(UInt64(Self.read(a))); Console.writeLine(" is off")
            return false
        }
        return true
    }

    /// `powerOn` for callers outside a port (the monitor's `power ps`).
    static func powerWordOn(_ a: UInt64) -> Bool {
        var v = read(a)
        if TypeCPowerWord.isOn(v) { return true }
        if v & TypeCPowerWord.autoEnable != 0 {
            write(a, TypeCPowerWord.dropAutoEnable(v)); Timer.delay(microseconds: 200); v = read(a)
        }
        write(a, TypeCPowerWord.requestOn(v))
        var tries = 0
        while tries < 100 && !TypeCPowerWord.reachedOn(read(a)) { Timer.delay(microseconds: 1000); tries += 1 }
        v = read(a)
        if TypeCPowerWord.reachedOn(v), v & TypeCPowerWord.sticky != 0 { write(a, v & ~TypeCPowerWord.sticky) }
        return TypeCPowerWord.reachedOn(read(a))
    }

    /// One pmgr2 PS word to on, by the procedure FreeBSD proved
    /// (TypeCPowerWord): left alone when already on.
    private func powerOn(_ a: UInt64) -> Bool {
        var v = Self.read(a)
        if TypeCPowerWord.isOn(v) { return true }
        if v & TypeCPowerWord.autoEnable != 0 {
            Self.write(a, TypeCPowerWord.dropAutoEnable(v))
            Timer.delay(microseconds: 200)
            v = Self.read(a)
        }
        Self.write(a, TypeCPowerWord.requestOn(v))
        var tries = 0
        while tries < 100 {
            v = Self.read(a)
            if TypeCPowerWord.reachedOn(v) { break }
            Timer.delay(microseconds: 1000)
            tries += 1
        }
        if TypeCPowerWord.reachedOn(v), v & TypeCPowerWord.sticky != 0 {
            Self.write(a, v & ~TypeCPowerWord.sticky)
            v = Self.read(a)
        }
        if tracing { say("PS "); hex(a, 10); Console.write(" -> "); hex(UInt64(v)); Console.putByte(0x0a) }
        return TypeCPowerWord.reachedOn(v)
    }

    /// DISPEXT sub-domains (parents first), the PSD votes for this ATC, its
    /// USB_AON/USB words, then a liveness check of the PHY. Never touches
    /// ATCn_COMMON, DISPEXT SYS/CPU or the DCPEXT's RUN bit.
    func powerUp() -> Bool {
        guard gatesOn() else { return false }
        for a in port.dispextPS where !powerOn(a) { say("DISPEXT sub-domain did not come on\n"); return false }
        for slot in port.psdSlots {
            let base = TypeCDPPort.psdDashboard + 0x100 * UInt64(slot)
            Self.write(base + 0x90, 0)
            var ack: UInt32 = 0, cur: UInt32 = 0
            var i = 0
            while i < 100_000 {
                ack = Self.read(base + 0xbc); cur = Self.read(base + 0x80)
                if TypeCPowerWord.psdGranted(ack: ack, current: cur) { break }
                Timer.delay(microseconds: 10)
                i += 1
            }
            if tracing {
                say("PSD slot "); hex(UInt64(slot), 2); Console.write(" cur "); hex(UInt64(cur))
                Console.write(" ack "); hex(UInt64(ack)); Console.putByte(0x0a)
            }
            if cur & 7 > 2 { say("PSD vote refused\n"); return false }
        }
        for a in port.atcPS where !powerOn(a) { say("ATC USB power did not come on\n"); return false }
        let pdc0 = Self.read(port.phyCore + UInt64(TypeCDPLayout.pdc0))
        if pdc0 == 0xffff_ffff { say("ATC PHY reads all-ones: not powered\n"); return false }
        return true
    }

    /// ATCn_COMMON_DP_0, the DP stream's domain. FreeBSD opens it (tun_open,
    /// `tbt=1`) after the PHY is in DP mode, not with the rest of the power.
    func powerDPStream() -> Bool {
        if !powerOn(port.dpPS) { say("ATCn_COMMON_DP_0 did not come on\n"); return false }
        return true
    }

    /// PMGR ATC DP clock source = sel(rate), then wait for bit 30 (busy) to clear.
    private func writeClockSource(_ rate: UInt32) {
        let sel: UInt32
        switch rate {
        case TypeCDPLayout.rateRBR: sel = 0xa
        case TypeCDPLayout.rateHBR: sel = 0x9
        case TypeCDPLayout.rateHBR2: sel = 0x8
        case TypeCDPLayout.rateHBR3: sel = 0x7
        default: sel = 0
        }
        let a = port.dpClockSource
        Self.write(a, (Self.read(a) & ~0x0f00_0000) | sel << 24)
        var i = 0
        while Self.read(a) & (1 << 30) != 0 && i < 1000 { Timer.delay(microseconds: 100); i += 1 }
        say("PMGR DP clock "); hex(a, 10); Console.write(" sel "); hex(UInt64(sel), 1)
        Console.write(" -> "); hex(UInt64(Self.read(a))); Console.putByte(0x0a)
    }

    // MARK: - walking a sequence

    /// Settle after every PHY / dpxbar write. Port 4 (atc3) only retrains
    /// when the sequence runs at console speed — `writes` (and FreeBSD, which
    /// prints each write) lights it, 1 us between writes does not — so the
    /// quiet path waits. 50 us, 0.5 ms and 5 ms all light it on the J873;
    /// the default keeps ten times the smallest that did.
    static var writeSettle: UInt64 = 500

    /// Run `steps` over `base` (the PHY core or the dpxbar). False on a poll
    /// that never settled; the sequence stops there.
    private func run(_ steps: [TypeCDPLayout.Step], at base: UInt64) -> Bool {
        for s in steps {
            switch s {
            case .rmw(let o, let mask, let value):
                let a = base + UInt64(o)
                let old = Self.read(a)
                Self.write(a, (old & ~mask) | value)
                Timer.delay(microseconds: 1)
                if traceWrites { traceWrite(base, o, old, Self.read(a)) } else { Timer.delay(microseconds: Self.writeSettle) }
            case .poll(let o, let mask, let expect):
                let a = base + UInt64(o)
                var i = 0
                while Self.read(a) & mask != expect {
                    if i >= 1000 {
                        say("poll at +"); hex(UInt64(o), 5); Console.write(" stuck at "); hex(UInt64(Self.read(a)))
                        Console.putByte(0x0a)
                        return false
                    }
                    Timer.delay(microseconds: 1)
                    i += 1
                }
            case .tunables(let t):
                for (o, mask, value) in TypeCDPLayout.tunables(t) {
                    let a = base + UInt64(o)
                    let old = Self.read(a)
                    Self.write(a, (old & ~mask) | (value & mask))
                    Timer.delay(microseconds: 1)
                    if traceWrites { traceWrite(base, o, old, Self.read(a)) } else { Timer.delay(microseconds: Self.writeSettle) }
                }
            case .delay(let us):
                Timer.delay(microseconds: UInt64(us))
            }
        }
        return true
    }

    private func phy(_ o: UInt32) -> UInt32 { Self.read(port.phyCore + UInt64(o)) }

    // MARK: - the PHY

    /// initACIO(mode 3) + initAUX in the orientation the PD reported.
    func phyDPMode(flipped f: Bool) -> Bool {
        if phyUp && f != flipped { phyDown() }
        if phyUp { return true }
        flipped = f
        if tracing {
            say("PHY before: PDC0 "); hex(UInt64(phy(TypeCDPLayout.pdc0)))
            Console.write(" PDC1 "); hex(UInt64(phy(TypeCDPLayout.pdc1)))
            Console.write(" XBAR "); hex(UInt64(phy(TypeCDPLayout.xbar)))
            Console.writeLine(f ? " (flipped)" : "")
        }
        guard run(TypeCDPLayout.phyDPMode(flipped: f), at: port.phyCore) else { return false }
        phyUp = true
        say("PHY in DP mode: PDC0 "); hex(UInt64(phy(TypeCDPLayout.pdc0)))
        Console.write(" (0x1b) PDC1 "); hex(UInt64(phy(TypeCDPLayout.pdc1)))
        Console.write(" (3) XBAR "); hex(UInt64(phy(TypeCDPLayout.xbar)))
        Console.write(f ? " (0x114)" : " (0x22014)"); Console.putByte(0x0a)
        return true
    }

    /// Back to reset (a replug, maybe the other way round). Power stays on.
    func phyDown() {
        if rate != 0 { _ = run(TypeCDPLayout.shutdownDPTX(), at: port.phyCore); rate = 0 }
        _ = run(TypeCDPLayout.phyDown(), at: port.phyCore)
        phyUp = false
    }

    /// The registers that say whether the PHY is driving DP, 32-bit reads
    /// only (a byte load on this MMIO can SError). Only once its power is on.
    func dumpPHY() {
        for a in port.atcPS where !TypeCPowerWord.reachedOn(Self.read(a)) {
            say("ATC power is off; not reading the PHY (it would hang)\n"); return
        }
        let pdc0 = phy(TypeCDPLayout.pdc0)
        guard pdc0 != 0xffff_ffff else { say("PHY reads all-ones: not powered\n"); return }
        let offs: [UInt32] = [0x60000, 0x60004, 0x60008, 0x60014, 0x60018, 0x6001c, 0x4c,
                              0x1e18, 0x1e1c, 0x1e24, 0x2000, 0x2040, 0x2044, 0xe08, 0xe10,
                              0x89f0, 0x119f0, 0x2308]
        for o in offs {
            say("phy +"); hex(UInt64(o), 5); Console.write(" = "); hex(UInt64(phy(o))); Console.putByte(0x0a)
        }
        for o: UInt64 in [0x00, 0x04, 0x08, 0x0c, 0x1c, 0x20, 0x24, 0x34, 0x38, 0x3c, 0x44, 0x48, 0x4c,
                          0x804, 0x818, 0x82c] {
            say("dpxbar +"); hex(o, 3); Console.write(" = "); hex(UInt64(Self.read(port.dpxbar + o))); Console.putByte(0x0a)
        }
    }

    // MARK: - the firmware's link-training calls

    /// The PHY work behind a dptx-port apcall, done before the reply goes
    /// back to the firmware.
    func perform(_ action: DPTXAction) {
        switch action {
        case .activate:
            _ = run(TypeCDPLayout.dpxbarActivate(mux: port.mux), at: port.dpxbar)
            if tracing { say("activate: dpxbar +0x44 "); hex(UInt64(Self.read(port.dpxbar + 0x44))); Console.putByte(0x0a) }
        case .setLinkRate(let r):
            if rate != 0 { _ = run(TypeCDPLayout.shutdownDPTX(), at: port.phyCore); rate = 0 }
            guard r != 0 else { say("SetLinkRate 0: DPTX shut down\n"); return }
            if setClockSource { writeClockSource(r) }
            guard phyUp, let steps = TypeCDPLayout.initDPTX(rate: r, flipped: flipped) else {
                say("SetLinkRate "); hex(UInt64(r), 2); Console.writeLine(phyUp ? ": not a DP 1.4 rate" : ": PHY not in DP mode")
                return
            }
            guard run(steps, at: port.phyCore) else { return }
            if clearCtrlBits {
                _ = run([.rmw(TypeCDPLayout.txDPCtrl0, mask: 0x481, value: 0)], at: port.phyCore)
            }
            rate = r
            say("initDPTX rate "); hex(UInt64(r), 2)
            Console.write(": TX_DP_CTRL0 "); hex(UInt64(phy(TypeCDPLayout.txDPCtrl0)))
            Console.write(" XBAR "); hex(UInt64(phy(TypeCDPLayout.xbar)))
            Console.write(flipped ? " (0x3c0114)" : " (0x3e2014)")
            Console.write(" clk sel "); hex(UInt64(phy(TypeCDPLayout.dpClockSelect)))
            Console.write(" en "); hex(UInt64(phy(TypeCDPLayout.dpClockEnable)))
            Console.write(" status "); hex(UInt64(phy(TypeCDPLayout.dpClockStatus))); Console.putByte(0x0a)
        case .setLanes(let n):
            if n != 4 { say("firmware asked for "); Console.writeDecimal(UInt64(n)); Console.writeLine(" lanes; the PHY is set up for 4") }
        case .willChangeLinkConfig:
            if linked { _ = run(TypeCDPLayout.dpxbarDown(mux: port.mux), at: port.dpxbar); linked = false }
        case .didChangeLinkConfig:
            _ = run(TypeCDPLayout.dpxbarUp(mux: port.mux), at: port.dpxbar)
            linked = true
            // The firmware's "power on -> off" at start drops the DISPEXT
            // sub-domains, and on DISPEXT1 (no AUTO_ENABLE) they stay off: the
            // first training squeaks through, every retrain fails. FreeBSD's
            // tun_open re-asserts them on each DidChange; so do we.
            for a in port.dispextPS where !powerOn(a) { say("DISPEXT sub-domain "); hex(a, 10); Console.writeLine(" did not come back on") }
            _ = powerDPStream()
            // FreeBSD's lit port 4 reads 0x145 0x145 0x11011 here.
            say("dpxbar status +0x804 "); hex(UInt64(Self.read(port.dpxbar + 0x804)))
            Console.write(" +0x818 "); hex(UInt64(Self.read(port.dpxbar + 0x818)))
            Console.write(" +0x82c "); hex(UInt64(Self.read(port.dpxbar + 0x82c))); Console.putByte(0x0a)
            if tracing {
                say("dpxbar up: +0 "); hex(UInt64(Self.read(port.dpxbar)))
                Console.write(" +0x20 "); hex(UInt64(Self.read(port.dpxbar + 0x20)))
                Console.write(" +0x44 "); hex(UInt64(Self.read(port.dpxbar + 0x44))); Console.putByte(0x0a)
            }
        case .deactivate, .none:
            break
        }
    }
}

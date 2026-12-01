// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The internal DisplayPort PHY (`/arm-io/dptx-phy`, `dptx-phy,t8152`) behind
// the M6 mini's HDMI port: the DCP trains DP to a DP->HDMI converter (PCON)
// through it. Like the ATC PHY on the USB-C ports, the t8152 firmware does not
// drive it — it asks the AP through the dptx-port apcalls (Activate,
// SetLinkRate, SetActiveLaneCount), and with nobody answering those with PHY
// work the AUX channel never reaches the sink.
//
// t8152 is not t8112: m1n1's dptx_phy.c layout (0x2200/0x4000/0x4404…) reads
// back 0 on the M6. This is the t8152 DPTX PHY power and training sequence,
// verified on M6 HDMI. P = reg[0] 0x31a740000 (PHY core), S = reg[1]
// 0x31a700000 (select / power shim). Every access sits behind the PS check: an
// unpowered t8152 window aborts or hangs the SoC.

import _Volatile

final class DPTXPhy {
    let core: UInt64          // P, reg[0]
    let shim: UInt64          // S, reg[1]
    private(set) var lanes: UInt32 = 0
    var tracing = true

    // P registers
    static let top: UInt64 = 0x0000          // [0] PHY en, [1] PLL en, [17] RBR
    static let pllCtl: UInt64 = 0x0408       // [6] override, [3] request, [2:0] target, [19] ACK
    static let pllSts: UInt64 = 0x0438       // [30] locked
    static let pllFreq: UInt64 = 0x06c0      // 4 words
    static let pllClkDrv: UInt64 = 0x08d0
    static let auxCmn: UInt64 = 0x1400       // [0] 0 = AUX on
    static let cmnCtl: UInt64 = 0x1c00       // [9:4] 0x3c at activate, 0x3f after RCAL
    static let rcalDone: UInt64 = 0x1c04
    static let rcalOvr: UInt64 = 0x1c18
    static let rcalRes: UInt64 = 0x1c24
    static let lanesCtl: UInt64 = 0x2400     // [0] go, [2] UHBR, [3] RBR
    static let lanesOff: UInt64 = 0x2420
    static func lane(_ i: UInt64) -> UInt64 { 0x4500 + 0x2800 * i }
    // S registers
    static let srcSel: UInt64 = 0x10
    static let topEnable: UInt64 = 0x48
    static let update: UInt64 = 0xa0

    /// pmgr2 PS words: DPTX_PHY itself, and the two FreeBSD switches on first.
    static let psPhy: UInt64 = 0x3_0070_16c0
    static let psExtra: [UInt64] = [0x3_0070_0460, 0x3_0070_0480]

    /// ADT asdc-* / lane-shm-regs-N records, core-relative.
    static let tunables: [(UInt64, UInt32, UInt32)] = [
        (0x5180, 0x01fff000, 0x00723000), (0x5184, 0xffffffff, 0x000002bc),
        (0x7980, 0x01fff000, 0x00723000), (0x7984, 0xffffffff, 0x000002bc),
        (0xa180, 0x01fff000, 0x00723000), (0xa184, 0xffffffff, 0x000002bc),
        (0xc980, 0x01fff000, 0x00723000), (0xc984, 0xffffffff, 0x000002bc),
        (0x4524, 0x03800000, 0x02800000), (0x6d24, 0x03800000, 0x02800000),
        (0x9524, 0x03800000, 0x02800000), (0xbd24, 0x03800000, 0x02800000),
        (0x0840, 0x0000000c, 0x00000008), (0x0860, 0x0001c000, 0x0000c000),
        (0x0898, 0x00000f00, 0x00000800), (0x089c, 0x000fe000, 0x000fe000),
        (0x0908, 0x07c00000, 0x04000000), (0x090c, 0x0000007c, 0x00000010),
        (0x068c, 0x0000007f, 0x0000003c), (0x069c, 0x0000007f, 0x00000032),
        (0x06ac, 0x0000007f, 0x00000032), (0x06bc, 0x0000007f, 0x0000005a),
        (0x1408, 0x000000fc, 0x00000084),
        (0x1c4c, 0x000ff800, 0x000ff800), (0x1c5c, 0x000000ff, 0x00000080),
        (0x1c60, 0x007fffff, 0x0052bc2e), (0x1c64, 0x02c00000, 0x00800000),
    ]

    /// pllConfigureFrequency: link-rate code -> 4 frequency words, RBR flag.
    static let rates: [(code: UInt32, f: (UInt32, UInt32, UInt32, UInt32), rbr: Bool)] = [
        (0x06, (0x000c2a1c, 0x00000000, 0x68006600, 0x0510023c), true),
        (0x0a, (0x000c29c2, 0x07fffffe, 0x68006600, 0x05100232), false),
        (0x14, (0x000c29c2, 0x07fffffe, 0x68001200, 0x05408032), false),
        (0x1e, (0x000c2aa3, 0x0bff7ffc, 0x68001200, 0x0540805a), false),
    ]
    static let freqMasks: (UInt32, UInt32, UInt32, UInt32) = (0x003c2fff, 0x0fffffff, 0xfc01ffff, 0x0ff3fe7f)

    init(core: UInt64, shim: UInt64) { self.core = core; self.shim = shim }

    private static func r(_ a: UInt64) -> UInt32 { VolatileMappedRegister<UInt32>(unsafeBitPattern: UInt(a)).load() }
    private static func w(_ a: UInt64, _ v: UInt32) { VolatileMappedRegister<UInt32>(unsafeBitPattern: UInt(a)).store(v) }
    private func p(_ o: UInt64) -> UInt32 { Self.r(core + o) }
    private func prmw(_ o: UInt64, _ mask: UInt32, _ val: UInt32) { Self.w(core + o, (p(o) & ~mask) | (val & mask)) }
    private func srmw(_ o: UInt64, _ mask: UInt32, _ val: UInt32) {
        Self.w(shim + o, (Self.r(shim + o) & ~mask) | (val & mask))
    }
    private func say(_ s: StaticString) { Console.write("dptx-phy: "); Console.write(s) }
    private func hex(_ v: UInt32) { Console.writeHex(UInt64(v), digits: 8) }

    /// A pmgr2 PS word to TARGET 0xf, waiting on ACTUAL — FreeBSD's procedure.
    private static func psOn(_ a: UInt64) -> Bool {
        var v = r(a)
        if v & 0xf0 == 0xf0 { return true }
        w(a, (v & ~0xf) | 0xf)
        var i = 0
        while i < 10_000 { v = r(a); if v & 0xf0 == 0xf0 { return true }; Timer.delay(microseconds: 100); i += 1 }
        return false
    }

    /// Power, source select and the top-level PLL/AUX/PHY enables
    /// (apple_dcp_dptx_phy_power), before the dptx-port endpoint starts. nil if
    /// the PHY's power word does not come on — then nothing behind it is read.
    static func powerUp() -> DPTXPhy? {
        guard let adt = Platform.adt, let armIO = Platform.armIO,
              let node = adt.node(atPath: "/arm-io/dptx-phy"),
              let (r0, _) = adt.reg(node, index: 0), let (r1, _) = adt.reg(node, index: 1) else {
            Console.writeLine("dptx-phy: no /arm-io/dptx-phy with two windows"); return nil
        }
        for a in psExtra {
            let ok = psOn(a)
            Console.write("dptx-phy: PS "); Console.writeHex(a, digits: 10); Console.write(" = ")
            Console.writeHex(UInt64(r(a)), digits: 8); Console.writeLine(ok ? "" : " (NOT on)")
        }
        guard psOn(psPhy) else {
            Console.write("dptx-phy: DPTX_PHY PS "); Console.writeHex(UInt64(r(psPhy)), digits: 8)
            Console.writeLine(" did not come on; PHY untouched"); return nil
        }
        let phy = DPTXPhy(core: adt.resolve(r0, through: armIO), shim: adt.resolve(r1, through: armIO))
        phy.srmw(srcSel, 0xf, 0)                                  // source = the DCP
        let steps: [(UInt32, Bool)] = [(0x10, true), (0x20, true), (0x40, false),     // PLL
                                       (0x100, true), (0x200, true), (0x400, false),  // AUX
                                       (0x1, true), (0x2, true), (0x4, false)]        // PHY
        for (b, set) in steps { phy.srmw(topEnable, b, set ? b : 0); Timer.delay(microseconds: 1) }
        phy.prmw(auxCmn, 1, 0)                                     // AUX common on
        Console.write("dptx-phy: powered, top+0x48 "); Console.writeHex(UInt64(r(phy.shim + topEnable)), digits: 8)
        Console.write(" aux "); Console.writeHex(UInt64(phy.p(auxCmn)), digits: 8); Console.putByte(0x0a)
        return phy
    }

    /// The dptx-port apcall's PHY work (FreeBSD apple_dcp_dptx_call).
    func perform(_ action: DPTXAction) {
        switch action {
        case .activate: activate()
        case .deactivate: deactivate()
        case .setLinkRate(let code): _ = setLinkRate(code)
        case .setLanes(let n): setLanes(n)
        default: break
        }
    }

    /// pllPowerUp/Down: request 7/0 through the override, wait for the ACK;
    /// on power-up wait for the lock bit.
    @discardableResult
    func pllPower(_ on: Bool) -> Bool {
        prmw(Self.pllCtl, 1 << 6, 1 << 6)
        prmw(Self.pllCtl, 0x7, on ? 0x7 : 0)
        prmw(Self.pllCtl, 1 << 3, 1 << 3)
        var v: UInt32 = 0
        for _ in 0..<10 { Timer.delay(microseconds: 16); v = p(Self.pllCtl); if v & (1 << 19) != 0 { break } }
        prmw(Self.pllCtl, 1 << 3, 0)
        prmw(Self.pllCtl, 1 << 6, 0)
        if v & (1 << 19) == 0 { say(on ? "no ACK to PLL power up, ctl " : "no ACK to PLL power down, ctl "); hex(v); Console.putByte(0x0a) }
        guard on else { return true }
        var s: UInt32 = 0
        var i = 0
        while i < 1000 { s = p(Self.pllSts); if s & (1 << 30) != 0 { break }; Timer.delay(microseconds: 10); i += 1 }
        say(s & (1 << 30) != 0 ? "PLL locked, sts " : "PLL FAILED TO LOCK, sts "); hex(s); Console.putByte(0x0a)
        return s & (1 << 30) != 0
    }

    /// Activate: tunables, clock driver, PLL/AUX/PHY enables, RCAL.
    func activate() {
        for (o, m, v) in Self.tunables { prmw(o, m, v) }
        prmw(Self.pllClkDrv, 1 << 4, 1 << 4)
        prmw(Self.top, 1 << 1, 1 << 1)                 // activatePll
        prmw(Self.auxCmn, 1, 0)                        // AUX on
        prmw(Self.cmnCtl, 0x3f0, 0x3c << 4)            // activatePhy
        prmw(Self.top, 1, 1)
        Timer.delay(microseconds: 1)
        var i = 0
        while i < 100_000 && p(Self.rcalDone) & 1 == 0 { Timer.delay(microseconds: 10); i += 1 }
        if p(Self.rcalDone) & 1 == 0 { say("RCAL impedance did not finish (continuing)\n") }
        prmw(Self.cmnCtl, 0x3f0, 0x3f << 4)
        let c = (p(Self.rcalRes) >> 6) & 0x7f
        prmw(Self.rcalOvr, 0x7f << 15, c << 15)
        prmw(Self.rcalOvr, 1 << 14, 1 << 14)
        if tracing {
            say("activated: top "); hex(p(Self.top)); Console.write(" pll "); hex(p(Self.pllCtl))
            Console.write(" cmn "); hex(p(Self.cmnCtl)); Console.write(" rcal "); Console.writeDecimal(UInt64(c))
            Console.putByte(0x0a)
        }
    }

    func deactivate() {
        prmw(Self.lanesCtl, 1, 0)
        pllPower(false)
        lanes = 0
    }

    /// SetLinkRate: PHY down, PLL down, frequency words, shadow update pulse,
    /// RBR bits, PLL up (and wait for lock).
    @discardableResult
    func setLinkRate(_ code: UInt32) -> Bool {
        prmw(Self.lanesCtl, 1, 0)
        pllPower(false)
        guard code != 0 else { return true }
        guard let rate = Self.rates.first(where: { $0.code == code }) else {
            say("unsupported link rate "); hex(code); Console.putByte(0x0a); return false
        }
        let m = Self.freqMasks
        prmw(Self.pllFreq + 0x0, m.0, rate.f.0)
        prmw(Self.pllFreq + 0x4, m.1, rate.f.1)
        prmw(Self.pllFreq + 0x8, m.2, rate.f.2)
        prmw(Self.pllFreq + 0xc, m.3, rate.f.3)
        // S+0xa0 shadow-register update pulse.
        for (b, set) in [(UInt32(0x8), true), (0x4, true), (0x40000, true), (0x40000, false),
                         (0x80000, true), (0x80000, false), (0x4, false), (0x8, false)] {
            srmw(Self.update, b, set ? b : 0)
        }
        prmw(Self.lanesCtl, 1 << 2, 0)                                 // not UHBR
        prmw(Self.lanesCtl, 1 << 3, rate.rbr ? 1 << 3 : 0)
        prmw(Self.top, 1 << 17, rate.rbr ? 1 << 17 : 0)
        if tracing { say("link rate "); hex(code); Console.write(" top "); hex(p(Self.top)); Console.putByte(0x0a) }
        return pllPower(true)
    }

    /// SetActiveLaneCount: lanes n..3 get their power-down bits, mask, go.
    func setLanes(_ n: UInt32) {
        guard n > 0, n <= 4 else { return }
        let off: UInt32 = 0xf & ~((1 << n) - 1)
        prmw(Self.lanesCtl, 1, 0)
        for i: UInt64 in 0..<4 {
            let d = (off >> UInt32(i)) & 1
            let l = Self.lane(i)
            prmw(l + 0x64, 1 << 4, d << 4)
            prmw(l + 0x24, 1 << 4, d << 4)
            prmw(l + 0x24, 1 << 1, d << 1)
            prmw(l + 0x48, 1 << 0, d << 0)
            prmw(l + 0x48, 1 << 1, d << 1)
            prmw(l + 0x5c, 1 << 2, d << 2)
            prmw(l + 0x5c, 1 << 3, d << 3)
            prmw(l + 0x48, 1 << 4, d << 4)
        }
        prmw(Self.lanesOff, 0xf, off)
        prmw(Self.lanesCtl, 1, 1)
        lanes = n
        if tracing { say("lanes "); Console.writeDecimal(UInt64(n)); Console.write(" ctl "); hex(p(Self.lanesCtl)); Console.putByte(0x0a) }
    }
}

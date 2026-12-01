// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// USB-C DisplayPort alt mode on the M6 (t8152): the register sequences that
// put an ATC Type-C PHY into 4-lane DP, train it at a link rate, and route a
// DCPEXT's stream through the dpxbar to it. Pure data — the live driver
// (TypeCDP.swift) walks these lists over the PHY core and the dpxbar, and the
// host tests walk them over a fake register file and pin the readbacks the
// machine gave.
//
// Register tables and sequences for USB-C DP alt-mode, verified on two
// rear USB-C ports on the M6 — receptacle 2 (atc1 ->
// DCPEXT0) and receptacle 4 (atc3 -> DCPEXT1), both orientations:
//   phyDPMode   apple_dcp_alt_phy_up :2360 (initACIO mode 3 + initAUX)
//   initDPTX    apple_dcp_alt_dptx_init + alt_dptx4[] :2286
//   shutdown    apple_dcp_alt_dptx_down :2261
//   phyDown     apple_dcp_alt_phy_down :2471
//   dpxbar      crossbar activate / bring-up / clear sequence
//
// The two traps that cost the FreeBSD bring-up the most, both encoded here:
// XBAR[17:5] (the DP PMA select by orientation) must be written or the link
// trains and the screen stays black; and the dpxbar mux is the DCP's UFP
// endpoint << 1 — DCPEXT1 with mux 2 drives DCPEXT0's stream onto atc3.

enum TypeCDPLayout {
    /// One step of a sequence. Offsets are from the PHY core (or the dpxbar
    /// for the dpxbar lists); every access is 32 bits.
    enum Step: Equatable {
        /// `(old & ~mask) | value`, then 1 µs.
        case rmw(UInt32, mask: UInt32, value: UInt32)
        /// Wait (bounded, ~1 ms) for `(reg & mask) == expect`.
        case poll(UInt32, mask: UInt32, expect: UInt32)
        /// Apply one of the six ADT tunables (`tunables(_:)`).
        case tunables(Tunable)
        case delay(microseconds: UInt32)
    }

    /// The PHY tunables mode 3 applies. Identical on all four `atc-phy`
    /// nodes of the live J873 ADT; the triples below are core-relative (the
    /// ADT's own records are relative to each register space, e.g.
    /// ACIOPHY_CMN at +0x800), encoded in the per-port tunable tables.
    enum Tunable: Equatable {
        case aciophyCommon, cioPLLCore, atcFabric, dpPLLCore, dpPLLTop, auxShm
    }

    // MARK: - registers

    static let xbar: UInt32 = 0x4c              // CFG0_XBAR
    static let pdc0: UInt32 = 0x60000           // power-down control
    static let pdc1: UInt32 = 0x60004           // its status
    static let laneSwap: UInt32 = 0x60008
    static let dpClockSelect: UInt32 = 0x60014
    static let dpClockEnable: UInt32 = 0x60018
    static let dpClockStatus: UInt32 = 0x6001c
    static let auxSleep: UInt32 = 0x1e24        // AON_SLP2
    static let txDPCtrl0: UInt32 = 0x2000       // [21:19] rate, [6:4] pclk1, b13 pclk1 en
    static let wakeFSM: UInt32 = 0x2040
    static let wakeTimer: UInt32 = 0x2044
    static let dpPLLCmdOverride: UInt32 = 0xe08
    static let dpPLLFDControl: UInt32 = 0xe10
    static let logicalLane0Flipped: UInt32 = 0x89f0
    static let logicalLane0Unflipped: UInt32 = 0x119f0

    /// The dpxbar sits 0x74000 past the PHY core (`atcN-dpxbar`).
    static let dpxbarOffset: UInt64 = 0x74000
    static let dpxbarMux: UInt32 = 0x44

    // DP 1.4 link rates as the firmware names them (x 0.27 Gb/s).
    static let rateRBR: UInt32 = 0x06
    static let rateHBR: UInt32 = 0x0a
    static let rateHBR2: UInt32 = 0x14
    static let rateHBR3: UInt32 = 0x1e

    // MARK: - initACIO(mode 3) + initAUX

    /// Power-up reset, efuse tunables, XBAR = 4-lane DP with the PMA select
    /// for the plug orientation, DP tunables, lane swap, PHY reset release,
    /// then AUX up. Afterwards PDC0 reads 0x1b, PDC1 3, XBAR 0x114 flipped /
    /// 0x22014 unflipped. There is no PLL lock to poll: the DPPLL runs from
    /// its tunables.
    static func phyDPMode(flipped: Bool) -> [Step] {
        [
            .delay(microseconds: 1),
            .rmw(0x60030, mask: 0x1, value: 0x1),            // S2R_AON_SYNC_RST_N
            .rmw(pdc0, mask: 0x1, value: 0x1),               // SLEEP_B_SML_IN
            .poll(pdc1, mask: 0x1, expect: 0x1),
            .rmw(pdc0, mask: 0x2, value: 0x2),               // SLEEP_B_BIG_IN
            .poll(pdc1, mask: 0x2, expect: 0x2),
            .rmw(pdc0, mask: 0x4, value: 0),                 // CLAMP_EN = 0
            .rmw(pdc0, mask: 0x8, value: 0x8),               // AHB_RESET_N
            .tunables(.aciophyCommon),
            .tunables(.cioPLLCore),
            .rmw(xbar, mask: 0x1f, value: 0x14),             // PROTOCOL_MODE_SEL = 4-lane DP
            .rmw(xbar, mask: 0x3ffe0, value: flipped ? 0x100 : 0x22000),   // DP PMA select
            .tunables(.atcFabric),
            .tunables(.dpPLLCore),
            .tunables(.dpPLLTop),
            .tunables(.auxShm),
            .rmw(laneSwap, mask: 0x2, value: flipped ? 0x2 : 0),   // CFG_S2R_USB_LN_SWAP
            .rmw(pdc0, mask: 0x10, value: 0x10),             // ACIOPHY_RESET_N
            .rmw(auxSleep, mask: 0x100, value: 0x100),       // AUX_SML
            .rmw(auxSleep, mask: 0x40, value: 0x40),         // AUX_BIG
            .rmw(auxSleep, mask: 0x400, value: 0),           // AUX_CLAMPEN = 0
        ]
    }

    // MARK: - initDPTX

    /// The per-rate fields of initDPTX: TX_DP_CTRL0[21:19], the ALPM timer,
    /// the RBR-only DIV2_4 and the TX EQ preset. nil for a rate that is not
    /// DP 1.4.
    static func rateFields(_ rate: UInt32) -> (code: UInt32, alpm: UInt32, div: UInt32, eq: UInt32)? {
        switch rate {
        case rateRBR: return (0, 0xbb5, 1, 0x65)
        case rateHBR: return (1, 0xbb7, 0, 0x65)
        case rateHBR2: return (2, 0xbb8, 0, 0x40)
        case rateHBR3: return (3, 0xbb9, 0, 0x40)
        default: return nil
        }
    }

    /// A row whose value depends on the rate or the orientation.
    private static let perRate: UInt32 = 0xffff_ffff

    /// 4-lane DP PHY initialization sequence: lane
    /// power-up, rate, wake timer, 4 logical lanes, the per-lane block (lane 1
    /// at +0x9000), DIV2_4, TX EQ, pclk/ALPM, logical lane 0, PMA reset, WAKE.
    private static let dptx4: [(UInt32, UInt32, UInt32)] = [
        // lane power-up, as the CIO sequence
        (0x1e24, 0x1000, 0x1000), (0x1e24, 0x10000, 0x10000), (0x1e18, 0x2, 0x2),
        (0x1e18, 0x4, 0x4), (0x1e18, 0x1, 0), (0x1e18, 0x20, 0x20),
        (0x1e24, 0x4000, 0x4000), (0x1e24, 0x40000, 0x40000), (0x1e1c, 0x2, 0x2),
        (0x1e1c, 0x4, 0x4), (0x1e1c, 0x1, 0), (0x1e1c, 0x20, 0x20),
        // rate, wake SW timer, 4 logical lanes
        (0x2000, 0x380000, perRate), (0x2044, 0xffff, 0x4b0), (0x4c, 0x3c0000, 0x3c0000),
        // per lane
        (0x4c80, 0x40, 0x40), (0xdc80, 0x40, 0x40),
        (0x4fd4, 0x2000000, 0x2000000), (0x4fd4, 0x1800000, 0x800000),
        (0xdfd4, 0x2000000, 0x2000000), (0xdfd4, 0x1800000, 0x800000),
        (0x4d84, 0x1c0000, 0), (0x4fd4, 0x1, 0), (0x4fd4, 0x8, 0), (0x4fd4, 0x2, 0x2),
        (0x4fd4, 0x10, 0x10),
        (0x8904, 0x1c0000, 0), (0x8800, 0x10000000, 0), (0x8800, 0x80000000, 0),
        (0x8800, 0x20000000, 0x20000000), (0x8804, 0x1, 0x1),
        (0xdd84, 0x1c0000, 0), (0xdfd4, 0x1, 0), (0xdfd4, 0x8, 0), (0xdfd4, 0x2, 0x2),
        (0xdfd4, 0x10, 0x10),
        (0x11904, 0x1c0000, 0), (0x11800, 0x10000000, 0), (0x11800, 0x80000000, 0),
        (0x11800, 0x20000000, 0x20000000), (0x11804, 0x1, 0x1),
        (0x3c04, 0x2, 0x2), (0x3c04, 0x1, 0x1), (0xcc04, 0x2, 0x2), (0xcc04, 0x1, 0x1),
        // DIV2_4: 1 at RBR only
        (0x8684, 0x3, perRate), (0x4c80, 0x30, perRate), (0x11684, 0x3, perRate),
        (0xdc80, 0x30, perRate),
        // TX/RX EQ preset (0x40 at HBR2/HBR3, 0x65 below)
        (0x4eb0, 0x7e07ff, 0x1), (0x4e9c, 0x7f, perRate), (0x8b10, 0x7e07ff, 0x1),
        (0x8afc, 0x7f, perRate), (0xdeb0, 0x7e07ff, 0x1), (0xde9c, 0x7f, perRate),
        (0x11b10, 0x7e07ff, 0x1), (0x11afc, 0x7f, perRate),
        // pclk1 select + enable, ALPM timer
        (0x2000, 0x70, 0x10), (0x2000, 0x2000, 0x2000), (0x2044, 0xffff0000, perRate),
        // logical lane 0, by orientation (offset filled in)
        (0, 0, perRate),
        // PMA lane reset release, WAKE
        (0x2000, 0x4, 0x4), (0x2000, 0x8, 0x8), (0x2040, 0x10000, 0x10000),
    ]

    /// Rows in the initDPTX table: 64 (plus two leading clock-switch writes).
    static var dptxRowCount: Int { dptx4.count }

    /// initDPTX(4 lanes, `rate`): the DP clock switch onto the DPTX's own
    /// pclk, the RBR-only PLL writes, then the table. nil for a rate that is
    /// not DP 1.4. Run `shutdownDPTX` first when a rate is already set.
    /// Afterwards XBAR reads 0x3c0114 flipped / 0x3e2014 unflipped and
    /// TX_DP_CTRL0 `code << 19 | 0x201c`.
    static func initDPTX(rate: UInt32, flipped: Bool) -> [Step]? {
        guard let f = rateFields(rate) else { return nil }
        var s: [Step] = [
            .rmw(dpClockSelect, mask: 0x7, value: 0),        // SWITCH1_CLK_SELECT = DPTX pclk
            .rmw(dpClockEnable, mask: 0x1, value: 0x1),      // SWITCH1_PCLK1_EN
        ]
        if rate == rateRBR {
            s.append(.rmw(dpPLLFDControl, mask: 0x4, value: 0x4))
            s.append(.rmw(dpPLLCmdOverride, mask: 1 << 29, value: 1 << 29))
        }
        for (off, mask, val) in dptx4 {
            guard val == perRate else { s.append(.rmw(off, mask: mask, value: val)); continue }
            switch off {
            case 0x2000: s.append(.rmw(off, mask: mask, value: f.code << 19))
            case 0x2044: s.append(.rmw(off, mask: mask, value: f.alpm << 16))
            case 0x8684, 0x11684: s.append(.rmw(off, mask: mask, value: f.div))
            case 0x4c80, 0xdc80: s.append(.rmw(off, mask: mask, value: f.div << 4))
            case 0:
                s.append(.rmw(flipped ? logicalLane0Flipped : logicalLane0Unflipped,
                              mask: 0x4000, value: 0x4000))
            default: s.append(.rmw(off, mask: mask, value: f.eq))   // the TX EQ rows
            }
        }
        return s
    }

    /// dptx_main_shutdown: the clock switch off, WAKE off, the pclk enables
    /// and PMA lane reset, VCLK stopped.
    static func shutdownDPTX() -> [Step] {
        [
            .rmw(dpClockSelect, mask: 0, value: 0x7),
            .rmw(dpClockEnable, mask: 0x1, value: 0),
            .poll(dpClockStatus, mask: 0x1, expect: 0),
            .rmw(wakeFSM, mask: 1 << 16, value: 0),
            .rmw(txDPCtrl0, mask: (1 << 13) | (1 << 14) | (1 << 15), value: 0),
            .rmw(txDPCtrl0, mask: 1 << 2, value: 1 << 3),    // PMA_LANE_RESET_N = 0 (override on)
            .rmw(dpPLLFDControl, mask: 0, value: 1 << 2),
            .rmw(dpPLLCmdOverride, mask: 0, value: 1 << 29),
        ]
    }

    /// Back to reset for a replug, perhaps in the other orientation: AUX
    /// down, **both** logical-lane-0 marks cleared (initDPTX only ever sets
    /// them), lanes powered down, PHY reset. Run `shutdownDPTX` first if a
    /// rate is set. The power domains stay on.
    static func phyDown() -> [Step] {
        var s: [Step] = [
            .rmw(auxSleep, mask: 0, value: 0x400),           // AUX_CLAMPEN = 1
            .rmw(auxSleep, mask: 0x40, value: 0),
            .rmw(auxSleep, mask: 0x100, value: 0),
            .rmw(logicalLane0Flipped, mask: 0x4000, value: 0),
            .rmw(logicalLane0Unflipped, mask: 0x4000, value: 0),
            .rmw(auxSleep, mask: 0x55000, value: 0),         // LFPS_*_IN_FINAL
        ]
        for lane: UInt32 in 0..<2 {
            let cfg = 0x1e18 + 4 * lane
            s.append(.rmw(cfg, mask: 0x20, value: 0))        // lane AHB_RESET_N = 0
            s.append(.rmw(cfg, mask: 0, value: 0x1))         // lane CLAMP_EN = 1
            s.append(.rmw(cfg, mask: 0x4, value: 0))
            s.append(.rmw(cfg, mask: 0x2, value: 0))
        }
        s += [
            .rmw(pdc0, mask: 0x10, value: 0),
            .rmw(pdc0, mask: 0x8, value: 0),
            .rmw(pdc0, mask: 0, value: 0x4),
            .rmw(pdc0, mask: 0x2, value: 0),
            .poll(pdc1, mask: 0x2, expect: 0),
            .rmw(pdc0, mask: 0x1, value: 0),
            .poll(pdc1, mask: 0x1, expect: 0),
            .rmw(0x60030, mask: 0x1, value: 0),
        ]
        return s
    }

    // MARK: - dpxbar

    /// The dpxbar mux selector of a DCPEXT in alt mode: its
    /// `dp-switch-ufp-endpoint` << 1 (1 -> 2 for DCPEXT0, 2 -> 4 for DCPEXT1).
    static func mux(ufpEndpoint: UInt32) -> UInt32 { ufpEndpoint << 1 }

    /// The DFP side in alt mode is port 0, the dpphy: bit 8, pclk field at 8.
    private static let dfp: UInt32 = 0x100
    private static let dfpShift: UInt32 = 8

    /// Activate: connect the UFP to dfp port 0 — +0x44 fields [23:20] and
    /// [11:8] = mux. DCPEXT0 read back 0xff2ff2ff.
    static func dpxbarActivate(mux: UInt32) -> [Step] {
        [.rmw(dpxbarMux, mask: (0xf << 20) | (0xf << 8), value: (mux << 20) | (mux << 8))]
    }

    /// bringConnectionUp for pclk1, after DidChangeLinkConfig. Then 5 ms.
    static func dpxbarUp(mux: UInt32) -> [Step] {
        let ufp: UInt32 = 1 << mux
        return [
            .rmw(0x04, mask: ufp, value: 0),
            .rmw(0x1c, mask: ufp, value: 0),
            .rmw(0x34, mask: dfp, value: 0),
            .rmw(0x08, mask: 0, value: ufp),
            .rmw(0x20, mask: 0x7 << (3 * mux), value: 1 << (3 * mux)),
            .rmw(0x38, mask: 0x7 << dfpShift, value: 1 << dfpShift),
            .rmw(0x48, mask: 0x1, value: 0),                 // not UHBR
            .rmw(0x00, mask: 0, value: ufp),
            .rmw(0x0c, mask: 0, value: ufp),                 // A, pclk1
            .rmw(0x24, mask: 0, value: dfp),                 // B, pclk1
            .rmw(0x4c, mask: 0, value: dfp),
            .rmw(0x3c, mask: 0, value: ufp),
            .delay(microseconds: 5000),
        ]
    }

    /// takeConnectionDown, the register part: WillChangeLinkConfig on a link
    /// that is already up, and unplug.
    static func dpxbarDown(mux: UInt32) -> [Step] {
        let ufp: UInt32 = 1 << mux
        return [
            .rmw(0x3c, mask: ufp, value: 0),
            .rmw(0x00, mask: ufp, value: 0),
            .rmw(0x0c, mask: ufp, value: 0),
            .rmw(0x24, mask: dfp, value: 0),
            .delay(microseconds: 1),
            .rmw(0x08, mask: ufp, value: 0),
            .rmw(0x20, mask: 0x7 << (3 * mux), value: 0),
            .rmw(0x38, mask: 0x7 << dfpShift, value: 0),
            .rmw(0x04, mask: 0, value: ufp),
            .rmw(0x1c, mask: 0, value: ufp),
            .rmw(0x34, mask: 0, value: dfp),
        ]
    }

    // MARK: - tunables

    /// Core-relative `(offset, mask, value)`; applied as
    /// `(old & ~mask) | (value & mask)`.
    static func tunables(_ t: Tunable) -> [(UInt32, UInt32, UInt32)] {
        switch t {
        case .aciophyCommon: return aciophyCommon
        case .cioPLLCore: return cioPLLCore
        case .atcFabric: return atcFabric
        case .dpPLLCore: return dpPLLCore
        case .dpPLLTop: return dpPLLTop
        case .auxShm: return auxShm
        }
    }

    // tunable_ACIOPHY_CMN_DFLT: 5 records
    private static let aciophyCommon: [(UInt32, UInt32, UInt32)] = [
        (0x800, 0xfc0000, 0xfc0000), (0x84c, 0xff800, 0xff800), (0x85c, 0xff, 0x80),
        (0x860, 0x7fffff, 0x52bcac), (0x864, 0x2c00000, 0x800000),
    ]
    // tunable_CIOPLL_CORE_DFLT: 3 records
    private static let cioPLLCore: [(UInt32, UInt32, UInt32)] = [
        (0x1614, 0x3ffc0, 0x1d580), (0x1640, 0x7, 0x3), (0x1668, 0xffc, 0x5f0),
    ]
    // tunable_ATC_FABRIC: 62 records
    private static let atcFabric: [(UInt32, UInt32, UInt32)] = [
        (0x6c004, 0x3f003f, 0x200020), (0x6c00c, 0xf1, 0xa1), (0x6c010, 0x801f, 0x4),
        (0x6c018, 0x3f003f, 0x200020), (0x6c020, 0xf1, 0xa1), (0x6c024, 0x801f, 0x4),
        (0x6c02c, 0x7f007f, 0x410041), (0x6c034, 0xf1, 0x71), (0x6c038, 0x801f, 0x4), (0x6c040, 0x1f, 0x10),
        (0x6c048, 0x801f, 0x4), (0x6c050, 0x7f007f, 0x450045), (0x6c058, 0xf1, 0x51), (0x6c05c, 0x801f, 0x4),
        (0x6c064, 0x3f, 0x20), (0x6c06c, 0x801f, 0x4), (0x6c074, 0x1, 0x1), (0x6c078, 0x801f, 0x4),
        (0x6c080, 0x1f001f, 0x100010), (0x6c084, 0xf1, 0x11), (0x6c088, 0x1, 0x1), (0x6c08c, 0x1, 0x1),
        (0x6c090, 0x801f, 0x4), (0x6c098, 0x1f001f, 0x100010), (0x6c09c, 0xf1, 0x11), (0x6c0a0, 0x801f, 0x4),
        (0x6c0a8, 0xff, 0xa0), (0x6c0ac, 0x801f, 0x4), (0x6c0b4, 0x3f, 0x20), (0x6c0bc, 0x801f, 0x4),
        (0x6c0c4, 0x3f, 0x20), (0x6c0cc, 0x801f, 0x4), (0x6c0d4, 0xf, 0x8), (0x6c0d8, 0x801f, 0x4),
        (0x6c0e0, 0x1f001f, 0x180018), (0x6c0e4, 0x801f, 0x4), (0x6c0ec, 0x1f001f, 0x180018),
        (0x6c0f0, 0x801f, 0x4), (0x6c0f8, 0x1f001f, 0x180018), (0x6c0fc, 0x801f, 0x4),
        (0x6c104, 0x1f001f, 0x180018), (0x6c108, 0x801f, 0x4), (0x6c110, 0x1, 0x1), (0x6c114, 0x801f, 0x4),
        (0x6c11c, 0x801f, 0x4), (0x6c124, 0x801f, 0x4), (0x6c12c, 0x801f, 0x4), (0x6c134, 0x801f, 0x4),
        (0x6c13c, 0xffffffff, 0x1010101), (0x6c140, 0x801f, 0x4), (0x6c148, 0x801f, 0x4),
        (0x6c150, 0xffffffff, 0x1010101), (0x6c154, 0xffff, 0x101), (0x6c158, 0x801f, 0x4),
        (0x6c160, 0x801f, 0x4), (0x6c168, 0x801f, 0x4), (0x6c170, 0x801f, 0x4), (0x6c178, 0x801f, 0x4),
        (0x6c180, 0xffffffff, 0x1010101), (0x6c184, 0x801f, 0x4), (0x6c18c, 0x801f, 0x4),
        (0x6c194, 0x801f, 0x4),
    ]
    // tunable_DPPLL_CORE_DFLT: 6 records
    private static let dpPLLCore: [(UInt32, UInt32, UInt32)] = [
        (0x1040, 0xc, 0x8), (0x1060, 0x1c000, 0xc000), (0x1098, 0xf00, 0x800), (0x109c, 0xfe000, 0xfe000),
        (0x1108, 0x7c00000, 0x4000000), (0x110c, 0x7c, 0x10),
    ]
    // tunable_DPPLL_TOP_DFLT: 4 records
    private static let dpPLLTop: [(UInt32, UInt32, UInt32)] = [
        (0xe8c, 0x7f, 0x3c), (0xe9c, 0x7f, 0x32), (0xeac, 0x7f, 0x32), (0xebc, 0x7f, 0x5a),
    ]
    // tunable_ASDC_AUX_SHM_DFLT: 1 record
    private static let auxShm: [(UInt32, UInt32, UInt32)] = [
        (0x2308, 0xfc, 0x84),
    ]
}

// MARK: - the PD controller's view of the port

/// SN2012 DATA_STATUS (IECS register 0x5f), the bits DP alt mode needs.
struct TypeCDataStatus: Equatable {
    let raw: UInt32
    init(_ raw: UInt32) { self.raw = raw }

    var connected: Bool { raw & 1 != 0 }
    /// The plug is upside down (CC2): selects the PMA, lane swap and LL0.
    var flipped: Bool { raw & (1 << 1) != 0 }
    /// USB3 alongside 2-lane DP (pin assignment D). Only 4-lane is driven.
    var twoLaneDP: Bool { raw & (1 << 5) != 0 }
    var dpAltMode: Bool { raw & (1 << 8) != 0 }
    var pinAssignment: UInt32 { (raw >> 10) & 0x3 }
    var irqHPD: Bool { raw & (1 << 13) != 0 }
    var hpd: Bool { raw & (1 << 15) != 0 }
    var thunderbolt: Bool { raw & (1 << 16) != 0 }
    var usb4: Bool { raw & (1 << 23) != 0 }

    /// What lighting the port needs: DP entered and the sink's HPD high.
    var displayReady: Bool { dpAltMode && hpd }
}

/// SN2012 STATUS (IECS register 0x1a).
struct TypeCStatus: Equatable {
    let raw: UInt32
    init(_ raw: UInt32) { self.raw = raw }

    var plugPresent: Bool { raw & 1 != 0 }
    var connectionState: UInt32 { (raw >> 1) & 0x7 }
    var connected: Bool { connectionState >= 6 }
    /// State 4: only Ra seen — an e-marked cable with nothing (no sink) at the
    /// far end. The AOC's own cable does this; a plain C-C cable works.
    var raOnly: Bool { connectionState == 4 }
    var powerSource: Bool { raw & (1 << 5) != 0 }
    var dataDFP: Bool { raw & (1 << 6) != 0 }
}

// MARK: - the two rear ports

/// Everything that tells one rear USB-C receptacle from the other on the
/// J873. The PHY core, PD USID, dptx target and UFP endpoint are what the
/// ADT says (`atc-phyN`, `hpmN`, `atcN-dpphy`, `dp-switch-ufp-endpoint`);
/// the PS words and PSD slots are pmgr2 registers the tree publishes only as
/// opaque tables, verified on real M6 hardware.
struct TypeCDPPort {
    /// Receptacle number as macOS and FreeBSD count them (2 back-left, 4 back-right).
    let receptacle: Int
    let atc: Int
    let dcpext: Int
    let pdUSID: UInt8
    /// Physical PHY core; the dpxbar is +0x74000.
    let phyCore: UInt64
    /// connectTo / validateConnection target: die 0, dfp = atc, port 0 (dpphy).
    let target: UInt32
    let ufpEndpoint: UInt32
    /// PSD dashboard slots this ATC needs voted on (AON side, ATCn_COMMON).
    let psdSlots: [UInt32]
    /// AP-owned PS words to bring to TARGET 0xf: ATCn_USB_AON, ATCn_USB.
    let atcPS: [UInt64]
    /// ATCn_COMMON_DP_0, the DP stream's own domain (FreeBSD's `tbt-ps`,
    /// opened before lighting in alt mode too). AUX answers without it, the
    /// main link does not train.
    let dpPS: UInt64
    /// The DISPEXT sub-domains (ADMA, DBE, DPEXTn, GP0, GP1, GPL, PPP, DSC),
    /// parents first. DISPEXT1's are off at hand-over, and DCPEXT1's firmware
    /// asserts when its ep 0x24 starts without them.
    let dispextPS: [UInt64]
    /// The power gates that must read on before any DCPEXT register is
    /// touched: SBR, POSTOFFICE, DISPEXTn_SYS, DISPEXTn_CPU. Never written.
    let gatePS: [UInt64]
    /// PMGR clock source of this ATC's DP stream 0 (`setATCDpClockSource`):
    /// 0x300020000 + 0x44 + 8·atc. [27:24] = sel by link rate, bit 30 busy.
    var dpClockSource: UInt64 { 0x3_0002_0044 + 8 * UInt64(atc) }
    /// The DISPEXT's bandwidth-request register in the PMC, what
    /// rt_bandwidth_setup_ap answers. DISPEXT0's was read on the M6;
    /// DISPEXT1's is the next slot, inferred.
    let bandwidthRequest: UInt64

    var mux: UInt32 { TypeCDPLayout.mux(ufpEndpoint: ufpEndpoint) }
    var dpxbar: UInt64 { phyCore + TypeCDPLayout.dpxbarOffset }
    var dcpPath: StaticString { dcpext == 0 ? "/arm-io/dcpext0" : "/arm-io/dcpext1" }
    var dispPath: StaticString { dcpext == 0 ? "/arm-io/dispext0" : "/arm-io/dispext1" }

    /// The PSD dashboard (pmgr2 PSD votes), slot n at +0x100 n.
    static let psdDashboard: UInt64 = 0x3_03a1_0000

    static let j873: [TypeCDPPort] = [
        TypeCDPPort(receptacle: 2, atc: 1, dcpext: 0, pdUSID: 0x0a,
                    phyCore: 0x4_0b00_0000, target: 0x8010, ufpEndpoint: 1,
                    psdSlots: [0x48, 0x38],
                    atcPS: [0x3_0829_0140, 0x3_0829_0160], dpPS: 0x3_0829_0040,
                    dispextPS: [0x3_0070_0da0, 0x3_0070_0dc0, 0x3_0070_0de0, 0x3_0070_0e20,
                                0x3_0070_0e40, 0x3_0070_0e60, 0x3_0070_0e80, 0x3_0070_1260],
                    gatePS: [0x3_0070_0820, 0x3_0070_0be0, 0x3_0070_0860, 0x3_0070_0e00],
                    bandwidthRequest: 0x3_0282_c000),
        TypeCDPPort(receptacle: 4, atc: 3, dcpext: 1, pdUSID: 0x08,
                    phyCore: 0x4_1300_0000, target: 0x8030, ufpEndpoint: 2,
                    psdSlots: [0x4a, 0x3a],
                    atcPS: [0x3_0829_01c0, 0x3_0829_01e0], dpPS: 0x3_0829_00c0,
                    dispextPS: [0x3_0070_0a40, 0x3_0070_0a60, 0x3_0070_0a80, 0x3_0070_0ac0,
                                0x3_0070_0ae0, 0x3_0070_0b00, 0x3_0070_0b20, 0x3_0070_1020],
                    gatePS: [0x3_0070_0820, 0x3_0070_0be0, 0x3_0070_0780, 0x3_0070_0aa0],
                    bandwidthRequest: 0x3_0283_0000),
    ]

    static func j873(receptacle r: Int) -> TypeCDPPort? {
        for p in j873 where p.receptacle == r { return p }
        return nil
    }
}

// MARK: - pmgr2 power words

/// The pmgr2 PS-word procedure the FreeBSD driver proved on these domains
/// (apple_dcp_tun_ps): early out when already on, clear AUTO_ENABLE first,
/// TARGET [3:0], wait ACTUAL [7:4], then clear bits 30 and 10. The early out
/// matters: PMGR.setMode rewrites TARGET unconditionally, and a word iBoot
/// left on is better left alone (ATCn_COMMON went *off* that way).
enum TypeCPowerWord {
    static func isOn(_ v: UInt32) -> Bool { v & 0xf == 0xf && (v >> 4) & 0xf == 0xf && v & (1 << 30) == 0 }
    static let autoEnable: UInt32 = 1 << 28
    /// The value written to drop AUTO_ENABLE (and the W1C gate bits) first.
    static func dropAutoEnable(_ v: UInt32) -> UInt32 { v & 0xefff_fcff }
    static func requestOn(_ v: UInt32) -> UInt32 { (v & ~0x30f) | 0xf }
    static func reachedOn(_ v: UInt32) -> Bool { (v >> 4) & 0xf == 0xf }
    static let sticky: UInt32 = (1 << 30) | (1 << 10)

    /// A PSD dashboard slot is granted when +0xbc b0 is set and +0x80 [2:0] is 0.
    static func psdGranted(ack: UInt32, current: UInt32) -> Bool { ack & 1 != 0 && current & 7 == 0 }
}

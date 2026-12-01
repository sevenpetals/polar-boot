// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// Pins the USB-C DP alt-mode PHY bring-up, initDPTX, and activate sequences
/// verified on M6 rear ports. The sequences run over a fake
/// register file that starts at zero, the PHY's state at hand-over for the
/// registers that matter here, and answers every poll as satisfied (PDC1 is
/// hardware status; the fake mirrors PDC0's sleep bits into it).
final class TypeCDPLayoutTests: XCTestCase {
    private final class Regs {
        var r: [UInt32: UInt32] = [:]
        var writes = 0
        subscript(o: UInt32) -> UInt32 { r[o] ?? 0 }

        func run(_ steps: [TypeCDPLayout.Step]) {
            for s in steps {
                switch s {
                case .rmw(let o, let mask, let value):
                    r[o] = (self[o] & ~mask) | value
                    writes += 1
                    // PDC1 follows PDC0's SLEEP_B_SML/BIG requests.
                    if o == TypeCDPLayout.pdc0 { r[TypeCDPLayout.pdc1] = self[o] & 0x3 }
                case .tunables(let t):
                    for (o, mask, value) in TypeCDPLayout.tunables(t) {
                        r[o] = (self[o] & ~mask) | (value & mask)
                        writes += 1
                    }
                case .poll(let o, let mask, let expect):
                    XCTAssertEqual(self[o] & mask, expect, "poll at \(String(o, radix: 16))")
                case .delay:
                    break
                }
            }
        }
    }

    // MARK: - initACIO(3) + initAUX

    func testPHYDPModeReadbacks() {
        for flipped in [true, false] {
            let regs = Regs()
            regs.run(TypeCDPLayout.phyDPMode(flipped: flipped))
            XCTAssertEqual(regs[TypeCDPLayout.pdc0], 0x1b)          // logged "PDC0 0x1b"
            XCTAssertEqual(regs[TypeCDPLayout.pdc1], 0x3)
            XCTAssertEqual(regs[TypeCDPLayout.xbar], flipped ? 0x114 : 0x22014)
            XCTAssertEqual(regs[TypeCDPLayout.laneSwap], flipped ? 0x2 : 0)
            // AUX_SML | AUX_BIG, clamp off (ASDC_AUX_SHM is at 0x2308, elsewhere).
            XCTAssertEqual(regs[TypeCDPLayout.auxSleep] & 0x540, 0x140)
        }
    }

    /// XBAR[17:5] is the black-screen trap: without it the link trains and
    /// DPCD 0x205 stays 0. Both orientations must write it.
    func testPHYDPModeWritesPMASelect() {
        for flipped in [true, false] {
            let pma = TypeCDPLayout.phyDPMode(flipped: flipped).contains {
                if case .rmw(TypeCDPLayout.xbar, mask: 0x3ffe0, value: _) = $0 { return true }
                return false
            }
            XCTAssertTrue(pma)
        }
    }

    func testTunableCountsAndCoreRelativeOffsets() {
        XCTAssertEqual(TypeCDPLayout.tunables(.aciophyCommon).count, 5)
        XCTAssertEqual(TypeCDPLayout.tunables(.cioPLLCore).count, 3)
        XCTAssertEqual(TypeCDPLayout.tunables(.atcFabric).count, 62)
        XCTAssertEqual(TypeCDPLayout.tunables(.dpPLLCore).count, 6)
        XCTAssertEqual(TypeCDPLayout.tunables(.dpPLLTop).count, 4)
        XCTAssertEqual(TypeCDPLayout.tunables(.auxShm).count, 1)
        // Every ATC_FABRIC record lands in its 0x198-byte space at +0x6c000.
        for (o, _, _) in TypeCDPLayout.tunables(.atcFabric) {
            XCTAssertTrue(o >= 0x6c000 && o + 4 <= 0x6c198)
        }
        // The first record as ioreg prints it: offset 4, 0x3f003f -> 0x200020.
        let first = TypeCDPLayout.tunables(.atcFabric)[0]
        XCTAssertEqual(first.0, 0x6c004); XCTAssertEqual(first.1, 0x3f003f); XCTAssertEqual(first.2, 0x200020)
    }

    // MARK: - initDPTX

    func testInitDPTXRowsAndRejectsNonDPRates() {
        XCTAssertEqual(TypeCDPLayout.dptxRowCount, 64)
        XCTAssertNil(TypeCDPLayout.initDPTX(rate: 0x0b, flipped: true))
        XCTAssertNil(TypeCDPLayout.initDPTX(rate: 0, flipped: true))
        // Two clock-switch writes in front; RBR adds two PLL writes.
        XCTAssertEqual(TypeCDPLayout.initDPTX(rate: TypeCDPLayout.rateHBR2, flipped: true)?.count, 66)
        XCTAssertEqual(TypeCDPLayout.initDPTX(rate: TypeCDPLayout.rateRBR, flipped: true)?.count, 68)
    }

    /// After phyDPMode + initDPTX: XBAR 0x3c0114 flipped / 0x3e2014 unflipped,
    /// TX_DP_CTRL0 = code << 19 | 0x201c, logical lane 0 on the right lane.
    func testInitDPTXReadbacks() {
        let rates: [(UInt32, UInt32)] = [(0x06, 0), (0x0a, 1), (0x14, 2), (0x1e, 3)]
        for flipped in [true, false] {
            for (rate, code) in rates {
                let regs = Regs()
                regs.run(TypeCDPLayout.phyDPMode(flipped: flipped))
                regs.run(TypeCDPLayout.initDPTX(rate: rate, flipped: flipped)!)
                XCTAssertEqual(regs[TypeCDPLayout.xbar], flipped ? 0x3c0114 : 0x3e2014)
                XCTAssertEqual(regs[TypeCDPLayout.txDPCtrl0], code << 19 | 0x201c)
                XCTAssertEqual(regs[TypeCDPLayout.logicalLane0Flipped], flipped ? 0x4000 : 0)
                XCTAssertEqual(regs[TypeCDPLayout.logicalLane0Unflipped], flipped ? 0 : 0x4000)
                XCTAssertEqual(regs[TypeCDPLayout.wakeFSM] & 0x10000, 0x10000)
                XCTAssertEqual(regs[TypeCDPLayout.dpClockEnable] & 1, 1)
                let f = TypeCDPLayout.rateFields(rate)!
                XCTAssertEqual(regs[TypeCDPLayout.wakeTimer], f.alpm << 16 | 0x4b0)
                XCTAssertEqual(regs[0x4e9c] & 0x7f, rate >= 0x14 ? 0x40 : 0x65)
                XCTAssertEqual(regs[0x8684] & 0x3, rate == 0x06 ? 1 : 0)
            }
        }
    }

    func testShutdownStopsTheLink() {
        let regs = Regs()
        regs.run(TypeCDPLayout.phyDPMode(flipped: true))
        regs.run(TypeCDPLayout.initDPTX(rate: TypeCDPLayout.rateHBR2, flipped: true)!)
        regs.r[TypeCDPLayout.dpClockStatus] = 0            // hardware follows the enable
        regs.run(TypeCDPLayout.shutdownDPTX())
        XCTAssertEqual(regs[TypeCDPLayout.dpClockSelect] & 7, 7)
        XCTAssertEqual(regs[TypeCDPLayout.dpClockEnable] & 1, 0)
        XCTAssertEqual(regs[TypeCDPLayout.wakeFSM] & 0x10000, 0)
        XCTAssertEqual(regs[TypeCDPLayout.txDPCtrl0] & 0xe00c, 0x8)   // pclk off, PMA in reset
        // A new rate after shutdown comes back to the same readback.
        regs.run(TypeCDPLayout.initDPTX(rate: TypeCDPLayout.rateHBR, flipped: true)!)
        XCTAssertEqual(regs[TypeCDPLayout.txDPCtrl0], 1 << 19 | 0x201c)
    }

    /// A replug may come back in the other orientation: phyDown must clear
    /// both logical-lane-0 marks, which initDPTX only ever sets.
    func testPHYDownClearsBothLogicalLane0Marks() {
        let regs = Regs()
        regs.run(TypeCDPLayout.phyDPMode(flipped: true))
        regs.run(TypeCDPLayout.initDPTX(rate: 0x14, flipped: true)!)
        regs.r[TypeCDPLayout.logicalLane0Unflipped] = 0x4000   // a stale mark from an earlier plug
        regs.r[TypeCDPLayout.dpClockStatus] = 0
        regs.run(TypeCDPLayout.shutdownDPTX())
        regs.run(TypeCDPLayout.phyDown())
        XCTAssertEqual(regs[TypeCDPLayout.logicalLane0Flipped], 0)
        XCTAssertEqual(regs[TypeCDPLayout.logicalLane0Unflipped], 0)
        XCTAssertEqual(regs[TypeCDPLayout.pdc0], 0x4)          // clamped, everything else off
        XCTAssertEqual(regs[TypeCDPLayout.pdc1], 0)
        // And the other orientation comes up clean.
        regs.run(TypeCDPLayout.phyDPMode(flipped: false))
        regs.run(TypeCDPLayout.initDPTX(rate: 0x14, flipped: false)!)
        XCTAssertEqual(regs[TypeCDPLayout.logicalLane0Flipped], 0)
        XCTAssertEqual(regs[TypeCDPLayout.xbar], 0x3e2014)
    }

    // MARK: - dpxbar

    func testMuxFromUFPEndpoint() {
        XCTAssertEqual(TypeCDPPort.j873(receptacle: 2)?.mux, 2)
        XCTAssertEqual(TypeCDPPort.j873(receptacle: 4)?.mux, 4)   // 2 here is the DCPEXT1 trap
    }

    /// DCPEXT0 read back 0xff2ff2ff after Activate: iBoot leaves the other
    /// nibbles at 0xf.
    func testActivateReadback() {
        let regs = Regs()
        regs.r[TypeCDPLayout.dpxbarMux] = 0xffff_ffff
        regs.run(TypeCDPLayout.dpxbarActivate(mux: 2))
        XCTAssertEqual(regs[TypeCDPLayout.dpxbarMux], 0xff2f_f2ff)
    }

    func testDpxbarUpThenDown() {
        for mux: UInt32 in [2, 4] {
            let ufp: UInt32 = 1 << mux
            let regs = Regs()
            regs.r[0x04] = ufp; regs.r[0x1c] = ufp; regs.r[0x34] = 0x100   // idle: inactive bits set
            regs.run(TypeCDPLayout.dpxbarUp(mux: mux))
            XCTAssertEqual(regs[0x04] & ufp, 0)
            XCTAssertEqual(regs[0x00] & ufp, ufp)
            XCTAssertEqual(regs[0x08] & ufp, ufp)
            XCTAssertEqual(regs[0x0c] & ufp, ufp)
            XCTAssertEqual(regs[0x3c] & ufp, ufp)
            XCTAssertEqual(regs[0x20], 1 << (3 * mux))
            XCTAssertEqual(regs[0x38], 0x100)
            XCTAssertEqual(regs[0x24], 0x100)
            XCTAssertEqual(regs[0x4c], 0x100)
            regs.run(TypeCDPLayout.dpxbarDown(mux: mux))
            for o: UInt32 in [0x00, 0x08, 0x0c, 0x3c, 0x20, 0x38, 0x24] { XCTAssertEqual(regs[o], 0, "+\(o)") }
            XCTAssertEqual(regs[0x04], ufp); XCTAssertEqual(regs[0x1c], ufp); XCTAssertEqual(regs[0x34], 0x100)
        }
    }

    // MARK: - PD status

    /// 0x80008113 is what the flipped 4-lane plug read on the M6.
    func testDataStatusDecode() {
        let d = TypeCDataStatus(0x8000_8113)
        XCTAssertTrue(d.connected); XCTAssertTrue(d.flipped); XCTAssertTrue(d.dpAltMode)
        XCTAssertTrue(d.hpd); XCTAssertFalse(d.twoLaneDP); XCTAssertFalse(d.irqHPD)
        XCTAssertFalse(d.thunderbolt); XCTAssertTrue(d.displayReady)
        XCTAssertFalse(TypeCDataStatus(0x111).displayReady)      // DP entered, no HPD yet
        XCTAssertFalse(TypeCDataStatus(0x8011).displayReady)     // HPD bit without DP
        XCTAssertTrue(TypeCDataStatus(0x2000).irqHPD)
    }

    func testStatusDecode() {
        XCTAssertTrue(TypeCStatus(0x9).raOnly)                   // state 4, plug present
        XCTAssertFalse(TypeCStatus(0x9).connected)
        XCTAssertTrue(TypeCStatus(0x6d).connected)               // state 6, source, DFP
        XCTAssertTrue(TypeCStatus(0x6d).powerSource)
        XCTAssertTrue(TypeCStatus(0x6d).dataDFP)
    }

    func testPowerWord() {
        XCTAssertTrue(TypeCPowerWord.isOn(0xff))
        XCTAssertFalse(TypeCPowerWord.isOn(0x4000_00ff))         // sticky bit 30
        XCTAssertFalse(TypeCPowerWord.isOn(0x300))
        XCTAssertEqual(TypeCPowerWord.dropAutoEnable(0x1000_0300), 0)
        XCTAssertEqual(TypeCPowerWord.requestOn(0x300), 0xf)
        XCTAssertTrue(TypeCPowerWord.psdGranted(ack: 1, current: 0))
        XCTAssertFalse(TypeCPowerWord.psdGranted(ack: 1, current: 2))
    }

    func testPortsTable() {
        let p2 = TypeCDPPort.j873(receptacle: 2)!, p4 = TypeCDPPort.j873(receptacle: 4)!
        XCTAssertEqual(p2.dpxbar, 0x4_0b07_4000)
        XCTAssertEqual(p4.dpxbar, 0x4_1307_4000)
        XCTAssertEqual(p2.target, 0x8010); XCTAssertEqual(p4.target, 0x8030)
        XCTAssertEqual(p2.pdUSID, 0x0a); XCTAssertEqual(p4.pdUSID, 0x08)
        XCTAssertEqual(p2.dispextPS.count, 8); XCTAssertEqual(p4.dispextPS.count, 8)
        XCTAssertNil(TypeCDPPort.j873(receptacle: 1))
    }
}

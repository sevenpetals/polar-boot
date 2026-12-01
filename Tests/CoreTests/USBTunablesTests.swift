// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// Which window each USB-C tunable belongs to.
///
/// This is a table of addresses to write someone else's registers through, so
/// the interesting tests are not "does it decode" but "did anyone quietly
/// change what we believe". Two days on the J813 went into establishing the
/// half that is known and, more usefully, the half that is not: a tunable
/// whose window is a guess must stay marked as a guess, because applying it at
/// the wrong base is a write into an unrelated block.
final class USBTunablesTests: XCTestCase {
    private func window(_ name: StaticString) -> USBTunables.Window? {
        USBTunables.entry(named: bytes(name))?.window
    }

    private func bytes(_ s: StaticString) -> UnsafeBufferPointer<UInt8> {
        UnsafeBufferPointer(start: s.utf8Start, count: s.utf8CodeUnitCount)
    }

    // MARK: - the USB2 path

    /// The six entries `USB.bringUp` applies, and where each one goes. These
    /// are the addresses the M5 boots through; a change here is a hardware
    /// behaviour change, not a refactor.
    func testTheUSB2PathIsExactlySixEntriesAtKnownWindows() {
        var usb2: [String] = []
        USBTunables.forEach { e in
            if e.usb2 { usb2.append(String(describing: e.name)) }
            return true
        }
        XCTAssertEqual(usb2, ["tunable_USB2PHY_DFLT", "tunable_USB2PHY_HOST",
                              "tunable_USB2PHY_DEV", "tunable_PIPE_HANDLER_DEFAULT",
                              "tunable_DRD_USB31_GBL_DEFAULT", "tunable_DRD_USB31_GBL_HOST"])
        // atc-phy reg[0] is the USB2 PHY (m1n1 `usb_drd_get_regs`), and
        // `_HOST` is SIG[14:12] — the only thing that selects host mode on
        // this generation.
        XCTAssertEqual(window("tunable_USB2PHY_DFLT"), .reg(0, 0))
        XCTAssertEqual(window("tunable_USB2PHY_HOST"), .reg(0, 0))
        XCTAssertEqual(window("tunable_USB2PHY_DEV"), .reg(0, 0))
        // usb-drd reg[3] is the pipehandler.
        XCTAssertEqual(window("tunable_PIPE_HANDLER_DEFAULT"), .reg(3, 0))
        // The DWC3 globals start at reg[0] + 0xc100, which is what puts the
        // entry at +0x100 on GUSB2PHYCFG0 and +0x2c on GUCTL. Any other base
        // lands the 0xffffffff-masked entries in the event-buffer array.
        XCTAssertEqual(window("tunable_DRD_USB31_GBL_HOST"), .reg(0, 0xc100))
        XCTAssertEqual(window("tunable_DRD_USB31_GBL_DEFAULT"), .reg(0, 0xc100))
    }

    /// The ACIOPHY core sub-offsets, from m1n1's `atc_tunables_t8122[]` — the
    /// table t8142 selects, not the legacy one. Catalogued for the USB3 work;
    /// the USB2 path does not touch the core at all.
    func testTheCoreSubOffsetsMatchTheTableT8142Selects() {
        XCTAssertEqual(window("tunable_ACIOPHY_TOP"), .reg(2, 0x0))
        XCTAssertEqual(window("tunable_AUSCMN_DIG"), .reg(2, 0x800))
        XCTAssertEqual(window("tunable_AUSCMN_SHM"), .reg(2, 0xa00))
        XCTAssertEqual(window("tunable_ACIOPHY_PLL_TOP"), .reg(2, 0x1000))
        XCTAssertEqual(window("tunable_AUSPLL_CORE"), .reg(2, 0x2200))
        XCTAssertEqual(window("tunable_CIO3PLL_TOP"), .reg(2, 0x2800))
        XCTAssertEqual(window("tunable_CIO3PLL_CORE"), .reg(2, 0x2a00))
        XCTAssertEqual(window("tunable_ACIOPHY_LANE_USBC0"), .reg(2, 0x5000))
        XCTAssertEqual(window("tunable_ATC_FABRIC"), .reg(2, 0x44000))
        // The lane blocks, 0x1000 apart, lane 1 at +0x7000 from lane 0.
        XCTAssertEqual(window("tunable_LN0_RX_TOP_USB_DFLT"), .reg(2, 0x9000))
        XCTAssertEqual(window("tunable_LN0_TX_SHM_USB_DFLT"), .reg(2, 0xd000))
        XCTAssertEqual(window("tunable_LN1_RX_TOP_USB_DFLT"), .reg(2, 0x10000))
        XCTAssertEqual(window("tunable_LN1_TX_SHM_USB_DFLT"), .reg(2, 0x14000))
        // The fabric bridge is its own window, not the core.
        XCTAssertEqual(window("tunable_ATCAXI2AF"), .reg(3, 0))
    }

    /// The nine whose window nothing establishes. On t6041 several have their
    /// own ADT reg window; t8142's `atc-phy` has four windows and no
    /// counterpart, so an address here would be invention. They must stay
    /// unresolved until something says otherwise, because `USB.bringUp` may
    /// only write what is known.
    func testTheUnresolvedWindowsStayUnresolved() {
        for name in ["tunable_ACIOPHY_LANE_USBC1", "tunable_ATC_COMMON_CFG",
                     "tunable_ATCAXI2AF_LIOA_IOA", "tunable_DRD_USB31_CFG_HOST",
                     "tunable_DRD_USB31_DBG_DEFAULT", "tunable_LINK_REGS_DEFAULT",
                     "tunable_BULK_FABRIC_DEFAULT", "tunable_AUSBC_DEBUG_DEFAULT",
                     "tunable_ATC_LINK_REGS", "tunable_AUSBC_BULK_FABRIC"] {
            var found: USBTunables.Window? = nil
            USBTunables.forEach { e in
                if String(describing: e.name) == name { found = e.window; return false }
                return true
            }
            XCTAssertEqual(found, .unresolved, "\(name) should have no established window")
        }
        let counts = USBTunables.counts()
        XCTAssertEqual(counts.usb2, 6)
        XCTAssertEqual(counts.unresolved, 10)
        XCTAssertGreaterThan(counts.total, counts.usb2 + counts.unresolved)
    }

    // MARK: - the encoding trap

    /// Two properties are `{u64 offset, u64 mask, u64 value}` and every other
    /// one is the 12-byte packed form. Both lengths divide by 12, so no length
    /// check can tell them apart — only this table can, which is why it
    /// carries the encoding per name.
    func testTheTwoTripleEncodedNamesAreMarked() {
        func encoding(_ name: StaticString) -> USBTunables.Encoding? {
            USBTunables.entry(named: bytes(name))?.encoding
        }
        XCTAssertEqual(encoding("tunable_ATC_LINK_REGS"), .triple64)
        XCTAssertEqual(encoding("tunable_AUSBC_BULK_FABRIC"), .triple64)
        XCTAssertEqual(encoding("tunable_USB2PHY_HOST"), .atc12)
        XCTAssertEqual(encoding("tunable_DRD_USB31_GBL_HOST"), .atc12)
    }

    /// The J813's own `tunable_ATC_LINK_REGS` bytes, decoded both ways. Read
    /// as the 12-byte form every entry comes out with size 0, which `apply`
    /// skips — so the whole property goes missing with no message at all.
    func testTripleEncodedBytesDecodeOnlyOneWay() {
        func le64(_ v: UInt64) -> [UInt8] { (0..<8).map { UInt8((v >> (UInt64($0) * 8)) & 0xff) } }
        var raw = le64(0x20) + le64(0x0ff0_0000) + le64(0x0d90_0000)
        raw += le64(0x24) + le64(0x001f_8000) + le64(0x000b_8000)
        raw += le64(0x60) + le64(0x0003_ffff) + le64(0x0000_0600)
        XCTAssertEqual(raw.count, 72)
        XCTAssertEqual(raw.count % Tunables.atcEntrySize, 0, "a length check cannot catch this")
        raw.withUnsafeBufferPointer { b in
            let p = ADTProperty(data: UnsafeRawPointer(b.baseAddress!), length: b.count)
            var right: [Tunables.Entry] = []
            Tunables.forEachTriple64(p) { right.append($0); return true }
            XCTAssertEqual(right.count, 3)
            XCTAssertEqual(right[0].offset, 0x20)
            XCTAssertEqual(right[0].mask, 0x0ff0_0000)
            XCTAssertEqual(right[0].value, 0x0d90_0000)
            XCTAssertEqual(right[2].offset, 0x60)
            XCTAssertEqual(right[2].value, 0x600)
            XCTAssertTrue(right.allSatisfy { $0.sizeBytes == 4 })

            var wrong: [Tunables.Entry] = []
            Tunables.forEachATC(p) { wrong.append($0); return true }
            XCTAssertTrue(wrong.allSatisfy { $0.sizeBytes == 0 },
                          "decoded as the 12-byte form every entry is size 0 and silently skipped")
        }
    }
}

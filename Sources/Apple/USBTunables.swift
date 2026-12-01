// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Which register window each of Apple's USB-C tunables belongs to.
//
// A tunable is a read-modify-write list the ADT ships per machine, and the
// bytes say `offset, mask, value` but never *what the offset is relative to*.
// Getting that wrong is not a no-op: it writes someone else's block. This file
// is the map, and it is pure arithmetic so the host tests can pin it.
//
// Three sources agree on the high-confidence half:
//
//   * m1n1's `atc_tunables_t8122[]` (`src/kboot_atc.c`) — the table t8142
//     selects, since `atc-phy,t8142` matches there and not in the legacy one.
//     It gives a sub-offset inside the `atc-phy` *core* window for every
//     `common-b` and `lane*` name, and `0` inside `axi2af` for the bridge.
//   * FreeBSD's `apple_atcphy.c`, which is the consumer: every `common*` and
//     `lane*` property is applied to the core window, only `tunable-axi2af`
//     to the axi2af window.
//   * m1n1's `usb.c`, which fixes `usb-drd` reg[0] as the DWC3 (globals at
//     +0xc100) and reg[3] as the pipehandler.
//
// The other half is not established. On t6041 several of these names have
// their *own* ADT reg window (`tools/t6041-probes/gen_tb_dts.py`); t8142's
// `atc-phy` has four windows and no counterpart, so the address would be a
// guess. Those entries carry `window == .unresolved` and **are never written
// during boot** — the monitor's `usb tunable <name> <address>` is how you try
// one, with the window stated out loud.
//
// `usb2` marks the entries the USB2 host path actually needs. The ACIOPHY core
// and its lanes are USB3/DisplayPort: macOS's `configureUSB2` touches only the
// `AUSBC_CFG_USB2PHY_BLK` and `AUSBC_CORE_EVT_BLK` registers and never an
// `ACIOPHY_*` one, which is also why m1n1's gadget runs with that core clamped.
// They are catalogued here for the USB3 work, not applied by `USB.bringUp`.

enum USBTunables {
    /// Which of the two nodes a tunable hangs off: `/arm-io/atc-phy<n>` or
    /// `/arm-io/usb-drd<n>`.
    enum Owner { case phy, drd }

    /// How the property's bytes are laid out. See `TunableEntries`.
    enum Encoding { case atc12, wide24, triple64 }

    /// Where the offsets are relative to.
    enum Window: Equatable {
        /// `reg[index]` of the owning node, plus a sub-offset inside it.
        case reg(Int, UInt64)
        /// No source establishes the window. Never written unattended.
        case unresolved
    }

    struct Entry {
        let name: StaticString
        let owner: Owner
        let window: Window
        let encoding: Encoding
        /// Part of the USB2 host bring-up, as opposed to catalogued for USB3.
        let usb2: Bool
    }

    /// Every tunable the J813's `atc-phy*` and `usb-drd*` nodes carry. Stops
    /// when `body` returns false. A function rather than an array: a global
    /// array is a heap allocation, and this is reachable before the heap is
    /// interesting.
    static func forEach(_ body: (Entry) -> Bool) {
        func emit(_ name: StaticString, _ owner: Owner, _ window: Window,
                  _ encoding: Encoding, _ usb2: Bool) -> Bool {
            body(Entry(name: name, owner: owner, window: window,
                       encoding: encoding, usb2: usb2))
        }

        // --- the USB2 path, in the order `USB.bringUp` applies it ----------
        // atc-phy reg[0] is the USB2 PHY itself (m1n1 `usb_drd_get_regs`).
        // `_DFLT` writes SIG and the register at +0x18; `_HOST` is the only
        // thing that puts SIG[14:12] into host mode on this generation, where
        // the M1's bits 16/20/22/23 are status and cannot be written.
        if !emit("tunable_USB2PHY_DFLT", .phy, .reg(0, 0), .atc12, true) { return }
        if !emit("tunable_USB2PHY_HOST", .phy, .reg(0, 0), .atc12, true) { return }
        if !emit("tunable_USB2PHY_DEV", .phy, .reg(0, 0), .atc12, true) { return }
        // usb-drd reg[3] is the pipehandler. m1n1 writes three registers here;
        // this adds the tree's own +0x44 bit 2, which nothing else applies.
        if !emit("tunable_PIPE_HANDLER_DEFAULT", .drd, .reg(3, 0), .atc12, true) { return }
        // The DWC3 global block: reg[0] + 0xc100, where +0x100 is GUSB2PHYCFG0
        // and +0x2c is GUCTL. Any other base puts the 0xffffffff-masked entries
        // at 0x580/0x584 into the event-buffer array, which is nonsense.
        if !emit("tunable_DRD_USB31_GBL_DEFAULT", .drd, .reg(0, 0xc100), .atc12, true) { return }
        if !emit("tunable_DRD_USB31_GBL_HOST", .drd, .reg(0, 0xc100), .atc12, true) { return }

        // --- the ATC fabric bridge -----------------------------------------
        // m1n1 looks for `tunable_ATC0AXI2AF` and falls back to this name,
        // which is the one the J813 has.
        if !emit("tunable_ATCAXI2AF", .phy, .reg(3, 0), .atc12, false) { return }

        // --- the ACIOPHY core: catalogued, not applied ----------------------
        // Sub-offsets from m1n1 `atc_tunables_t8122[]`, relative to reg[2].
        if !emit("tunable_ACIOPHY_TOP", .phy, .reg(2, 0x0), .atc12, false) { return }
        if !emit("tunable_AUSCMN_DIG", .phy, .reg(2, 0x800), .atc12, false) { return }
        if !emit("tunable_AUSCMN_SHM", .phy, .reg(2, 0xa00), .atc12, false) { return }
        if !emit("tunable_ACIOPHY_PLL_TOP", .phy, .reg(2, 0x1000), .atc12, false) { return }
        if !emit("tunable_AUSPLL_CORE", .phy, .reg(2, 0x2200), .atc12, false) { return }
        if !emit("tunable_CLKMON_CFG", .phy, .reg(2, 0x2600), .atc12, false) { return }
        if !emit("tunable_CIO3PLL_TOP", .phy, .reg(2, 0x2800), .atc12, false) { return }
        if !emit("tunable_CIO3PLL_CORE", .phy, .reg(2, 0x2a00), .atc12, false) { return }
        if !emit("tunable_CIO_SHIM", .phy, .reg(2, 0x4000), .atc12, false) { return }
        if !emit("tunable_ACIOPHY_LANE_USBC0", .phy, .reg(2, 0x5000), .atc12, false) { return }
        if !emit("tunable_AUX_TOP", .phy, .reg(2, 0x16000), .atc12, false) { return }
        if !emit("tunable_ATC_FABRIC", .phy, .reg(2, 0x44000), .atc12, false) { return }
        // The USB lane blocks. The CIO (Thunderbolt) siblings share these
        // windows and are deliberately absent: applying both would mean the
        // last one written wins.
        if !emit("tunable_LN0_RX_TOP_USB_DFLT", .phy, .reg(2, 0x9000), .atc12, false) { return }
        if !emit("tunable_LN0_RX_EQ_USB_EQA", .phy, .reg(2, 0xa000), .atc12, false) { return }
        if !emit("tunable_LN0_RX_SHM_USB_DFLT", .phy, .reg(2, 0xb000), .atc12, false) { return }
        if !emit("tunable_LN0_TX_TOP_USB_DFLT", .phy, .reg(2, 0xc000), .atc12, false) { return }
        if !emit("tunable_LN0_TX_SHM_USB_DFLT", .phy, .reg(2, 0xd000), .atc12, false) { return }
        if !emit("tunable_LN1_RX_TOP_USB_DFLT", .phy, .reg(2, 0x10000), .atc12, false) { return }
        if !emit("tunable_LN1_RX_EQ_USB_EQA", .phy, .reg(2, 0x11000), .atc12, false) { return }
        if !emit("tunable_LN1_RX_SHM_USB_DFLT", .phy, .reg(2, 0x12000), .atc12, false) { return }
        if !emit("tunable_LN1_TX_TOP_USB_DFLT", .phy, .reg(2, 0x13000), .atc12, false) { return }
        if !emit("tunable_LN1_TX_SHM_USB_DFLT", .phy, .reg(2, 0x14000), .atc12, false) { return }

        // --- window not established ----------------------------------------
        // `tunable_ACIOPHY_LANE_USBC1` would be core + 0x6000 by the 0x1000
        // lane stride, and its bytes are identical to USBC0's, but nothing
        // says so.
        if !emit("tunable_ACIOPHY_LANE_USBC1", .phy, .unresolved, .atc12, false) { return }
        // Their own reg window on t6041; t8142's four-window atc-phy has none.
        // macOS confirms they are separate windows rather than sub-offsets of
        // the bridge: `aciophy_apply_tunables` applies `tunable_ATCAXI2AF` at
        // its register-space index 29 but these two at **30 and 31**, three
        // distinct spaces. So the tempting guess — that they live inside
        // reg[3] next to `tunable_ATCAXI2AF` — is ruled out, and the index is
        // the driver's own slot numbering, which only maps to ADT `reg[]` for
        // the first few (index 0 is reg[0], and it is where the three
        // `USB2PHY_*` tunables go, which is where this table already puts
        // them). Resolving 30 and 31 needs the driver's `tRegisterSpaces`
        // table, which has not been decoded.
        if !emit("tunable_ATC_COMMON_CFG", .phy, .unresolved, .atc12, false) { return }
        if !emit("tunable_ATCAXI2AF_LIOA_IOA", .phy, .unresolved, .atc12, false) { return }
        // usb-drd has ten windows and no `reg-names`. reg[1] 0x402200000,
        // reg[5] 0x402a80000, reg[6] 0x402080000, reg[7] 0x40228d000 and
        // reg[8] 0x402980000 are all candidates and no source distinguishes
        // them. (The UTMI-clock counter is *not* among them: macOS's t8132
        // driver puts `AUSBC_CORE_EVT_BLK` at atc-phy reg[1] = usb-drd reg[4],
        // 0x402800000 — see doc/hardware.md, "macOS's own USB2 bring-up".)
        if !emit("tunable_DRD_USB31_CFG_HOST", .drd, .unresolved, .atc12, false) { return }
        if !emit("tunable_DRD_USB31_DBG_DEFAULT", .drd, .unresolved, .atc12, false) { return }
        if !emit("tunable_LINK_REGS_DEFAULT", .drd, .unresolved, .atc12, false) { return }
        if !emit("tunable_BULK_FABRIC_DEFAULT", .drd, .unresolved, .atc12, false) { return }
        if !emit("tunable_AUSBC_DEBUG_DEFAULT", .drd, .unresolved, .atc12, false) { return }
        // The two that are not the 12-byte form. Both lengths divide by 12, so
        // nothing but this table can tell.
        if !emit("tunable_ATC_LINK_REGS", .drd, .unresolved, .triple64, false) { return }
        if !emit("tunable_AUSBC_BULK_FABRIC", .drd, .unresolved, .triple64, false) { return }
    }

    /// The table entry for a name, or nil when the name is not one we know.
    static func entry(named name: UnsafeBufferPointer<UInt8>) -> Entry? {
        var found: Entry? = nil
        forEach { e in
            if equals(name, e.name) { found = e; return false }
            return true
        }
        return found
    }

    /// How many entries the table has, and how many of them the USB2 path
    /// applies. Exists so a test notices a name being dropped by accident.
    static func counts() -> (total: Int, usb2: Int, unresolved: Int) {
        var total = 0, usb2 = 0, unresolved = 0
        forEach { e in
            total += 1
            if e.usb2 { usb2 += 1 }
            if e.window == .unresolved { unresolved += 1 }
            return true
        }
        return (total, usb2, unresolved)
    }

    private static func equals(_ b: UnsafeBufferPointer<UInt8>, _ s: StaticString) -> Bool {
        s.withUTF8Buffer { p in
            guard b.count == p.count else { return false }
            for i in 0..<p.count where b[i] != p[i] { return false }
            return true
        }
    }
}

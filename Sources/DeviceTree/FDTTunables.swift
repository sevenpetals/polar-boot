// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The USB-C PHY's per-part correction, handed to the driver rather than applied.
//
// The ATC PHY is not set up at boot: it is set up when somebody plugs a cable
// in, which is long after we are gone. So Apple's tunables for it are not
// written to registers here — they are copied into the PHY's node as
// `<offset, mask, value>` triples, grouped by when the driver will need them
// (globally after power-on, or per lane per protocol once the cable announces
// itself), and the driver applies the group it wants. Without them USB3 and
// Thunderbolt do not work; USB2 still does, which is why every failure here
// ends in deleting what was written rather than refusing to boot.
//
// Two things come from outside the ADT. The register windows each group lives
// in are a per-SoC table (m1n1's `atc_tunables`), because the ADT's offsets are
// relative to a block and the driver's are relative to the PHY. And
// `apple,tunable-common-a` is not a tunable list at all: it is this particular
// part's calibration, read out of the fuse block a bit at a time and presented
// in the same triple form.
//
// m1n1's kboot_atc.c, whole, for the non-t8122 table.

enum FDTTunables {
    /// m1n1's `MAX_ATC_DEVS`.
    static let maxPorts = 8

    /// Every property this touches, for the cleanup: a half-written tunable
    /// list is worse than none, because the driver would apply half of it.
    static func forEachPropertyName(_ body: (StaticString) -> Void) {
        body("apple,tunable-axi2af")
        body("apple,tunable-common")
        body("apple,tunable-common-a")
        body("apple,tunable-common-a-cio")
        body("apple,tunable-common-a-auspll")
        body("apple,tunable-common-b")
        body("apple,tunable-lane0-dp")
        body("apple,tunable-lane1-dp")
        body("apple,tunable-lane0-usb")
        body("apple,tunable-lane1-usb")
        body("apple,tunable-lane0-cio")
        body("apple,tunable-lane1-cio")
    }

    /// (ADT property, tree property, where the block sits in the PHY, how big
    /// it is, whether a machine without it is broken). Several ADT lists land
    /// in one tree property, in this order — the order is the property.
    static func forEachGroup(_ body: (StaticString, StaticString, UInt64, UInt64, Bool) -> Bool) {
        // applied after power on or reset
        if !body("tunable_ATC0AXI2AF", "apple,tunable-axi2af", 0x0, 0x4000, true) { return }
        if !body("tunable_ATC_FABRIC", "apple,tunable-common-b", 0x45000, 0x4000, true) { return }
        if !body("tunable_USB_ACIOPHY_TOP", "apple,tunable-common-b", 0x0, 0x4000, true) { return }
        if !body("tunable_AUS_CMN_SHM", "apple,tunable-common-b", 0xa00, 0x4000, true) { return }
        if !body("tunable_AUS_CMN_TOP", "apple,tunable-common-b", 0x800, 0x4000, true) { return }
        if !body("tunable_AUSPLL_CORE", "apple,tunable-common-b", 0x2200, 0x4000, true) { return }
        if !body("tunable_AUSPLL_TOP", "apple,tunable-common-b", 0x2000, 0x4000, true) { return }
        if !body("tunable_CIO3PLL_CORE", "apple,tunable-common-b", 0x2a00, 0x4000, true) { return }
        if !body("tunable_CIO3PLL_TOP", "apple,tunable-common-b", 0x2800, 0x4000, true) { return }
        if !body("tunable_CIO_CIO3PLL_TOP", "apple,tunable-common-b", 0x2800, 0x4000, false) { return }
        // applied once a cable is connected, per lane and per protocol
        if !body("tunable_DP_LN0_AUSPMA_TX_TOP", "apple,tunable-lane0-dp", 0xc000, 0x1000, true) { return }
        if !body("tunable_DP_LN1_AUSPMA_TX_TOP", "apple,tunable-lane1-dp", 0x13000, 0x1000, true) { return }
        if !body("tunable_USB_LN0_AUSPMA_TX_TOP", "apple,tunable-lane0-usb", 0xc000, 0x1000, true) { return }
        if !body("tunable_USB_LN0_AUSPMA_RX_TOP", "apple,tunable-lane0-usb", 0x9000, 0x1000, true) { return }
        if !body("tunable_USB_LN0_AUSPMA_RX_SHM", "apple,tunable-lane0-usb", 0xb000, 0x1000, true) { return }
        if !body("tunable_USB_LN0_AUSPMA_RX_EQ", "apple,tunable-lane0-usb", 0xa000, 0x1000, true) { return }
        if !body("tunable_USB_LN1_AUSPMA_TX_TOP", "apple,tunable-lane1-usb", 0x13000, 0x1000, true) { return }
        if !body("tunable_USB_LN1_AUSPMA_RX_TOP", "apple,tunable-lane1-usb", 0x10000, 0x1000, true) { return }
        if !body("tunable_USB_LN1_AUSPMA_RX_SHM", "apple,tunable-lane1-usb", 0x12000, 0x1000, true) { return }
        if !body("tunable_USB_LN1_AUSPMA_RX_EQ", "apple,tunable-lane1-usb", 0x11000, 0x1000, true) { return }
        if !body("tunable_CIO_LN0_AUSPMA_TX_TOP", "apple,tunable-lane0-cio", 0xc000, 0x1000, true) { return }
        if !body("tunable_CIO_LN0_AUSPMA_RX_TOP", "apple,tunable-lane0-cio", 0x9000, 0x1000, true) { return }
        if !body("tunable_CIO_LN0_AUSPMA_RX_SHM", "apple,tunable-lane0-cio", 0xb000, 0x1000, true) { return }
        if !body("tunable_CIO_LN0_AUSPMA_RX_EQ", "apple,tunable-lane0-cio", 0xa000, 0x1000, true) { return }
        if !body("tunable_CIO_LN1_AUSPMA_TX_TOP", "apple,tunable-lane1-cio", 0x13000, 0x1000, true) { return }
        if !body("tunable_CIO_LN1_AUSPMA_RX_TOP", "apple,tunable-lane1-cio", 0x10000, 0x1000, true) { return }
        if !body("tunable_CIO_LN1_AUSPMA_RX_SHM", "apple,tunable-lane1-cio", 0x12000, 0x1000, true) { return }
        if !body("tunable_CIO_LN1_AUSPMA_RX_EQ", "apple,tunable-lane1-cio", 0x11000, 0x1000, true) { return }
    }

    /// The fuses, (address, first bit, how many bits, register offset, the
    /// field in that register). The address is in the fuse block, which is a
    /// different place from the PHY, and only 32-bit reads of it are legal.
    ///
    /// Only t8103's two ports are here. m1n1 has tables for t8112, t600x and
    /// t8122 as well; they are pure data and can be added when one of those
    /// machines is on the desk to check them against. A port with no table
    /// gets no `common-a` — which is what m1n1 does too, and means the PHY
    /// comes up without its calibration rather than not at all.
    /// Which half of the calibration an entry belongs to.
    ///
    /// **The flat list loses this, and that is a real defect, not a tidiness
    /// complaint.** On t8103 port 1 the same field — `AUS_VREG_TRIM`, a 5-bit
    /// `GENMASK(6, 2)` — is fused twice at the same address and bit, read 5 bits
    /// wide in the CIO3PLL group and 4 bits wide in the AUSPLL group. A consumer
    /// handed one flat table cannot tell them apart, applies them in order, and
    /// the 4-bit read wins: it drops bit 6, so a fuse of `0b10000` becomes 0x00
    /// where it should be 0x40 and the regulator trim is left at zero. That is
    /// enough to make the low-speed sideband deaf to the far end, which is what
    /// `lane_init.c:936 Timeout reading AT register` looks like from the ACIO
    /// firmware's side.
    ///
    /// m1n1 has the same encoding (`atc_fuses_t8103_port1[]`), so this is
    /// inherited rather than mis-transcribed — and the boundary exists only
    /// here, on the generating side. Nothing downstream can recover it.
    /// # What a consumer is supposed to do with these
    ///
    /// The two properties are a **partition**: `-cio` ++ `-auspll` is exactly
    /// the flat `-common-a`, in the same order. That is what makes them safe to
    /// add — but it is also the trap, because it means **applying one group
    /// alone is strictly less than what is applied today.**
    ///
    /// On t8103 port 1 the three rows m1n1 calls "some kind of workaround for
    /// port 1" are in `-cio`. A consumer that switches USB mode from the flat
    /// list to `-auspll` stops applying them, and USB3 on that port works today
    /// *because* the flat list applies everything. So `-auspll` is **not** a
    /// drop-in replacement for the flat list, and a consumer adopting it must
    /// decide deliberately what to do about those rows.
    ///
    /// ## The part nobody has measured
    ///
    /// The only mode with evidence is CIO: macOS leaves `AUS_VREG_TRIM` at
    /// 0x40, and applying the flat list in order leaves it at 0x00, which is
    /// the defect this split exists for. **What macOS leaves there in USB mode
    /// is unknown**, and the two answers imply different contracts:
    ///
    /// - **0x40 as well** — then the 4-bit row is simply wrong in every mode,
    ///   and the contract should be "take the trim from `-cio` whatever the
    ///   mode".
    /// - **0x00** — then the present split already says the right thing and
    ///   only needs writing down.
    ///
    /// Note which register this is before assuming the second:
    /// `AUS_COMMON_SHIM_BLK_VREG` belongs to the AUS **shared** block, so
    /// "the two modes want different regulator trims" is a claim that needs
    /// evidence rather than a default.
    ///
    /// The measurement is cheap and does not need any of this code: under
    /// macOS on an M1 Air, read bits 6:2 of `0x503000a04` with a USB3 device
    /// plugged and again with a USB4 one. Until verified on all boards, a
    /// consumer wanting the safe reading should treat `-cio` as the source of
    /// the trim in both modes, because that is the value the hardware is known
    /// to run with.
    enum FuseGroup {
        /// Everything the CIO3PLL side needs, including the three rows m1n1
        /// calls "some kind of workaround for port 1" — which is why this group
        /// is not optional for a USB-mode consumer either. See above.
        case cio
        /// The AUSPLL side. **Not self-sufficient on port 1**: see above.
        case auspll
    }

    static func forEachFuse(port: Int,
                            _ body: (UInt64, UInt32, UInt32, UInt64, UInt32, FuseGroup) -> Bool) {
        func cio(_ a: UInt64, _ b: UInt32, _ l: UInt32, _ o: UInt64, _ m: UInt32) -> Bool {
            body(a, b, l, o, m, .cio)
        }
        func aus(_ a: UInt64, _ b: UInt32, _ l: UInt32, _ o: UInt64, _ m: UInt32) -> Bool {
            body(a, b, l, o, m, .auspll)
        }
        if port == 0 {
            if !cio(0x2_3d2b_c434, 9, 6, cio3pllDCONCtrl, coarseBinEfuse0) { return }
            if !cio(0x2_3d2b_c434, 15, 6, cio3pllDCONCtrl, coarseBinEfuse1) { return }
            if !cio(0x2_3d2b_c434, 21, 2, cio3pllFracnCan, dllCalStartCapcode) { return }
            if !cio(0x2_3d2b_c434, 23, 3, cio3pllDTCVreg, dtcVregAdjust) { return }
            if !cio(0x2_3d2b_c434, 4, 5, ausCommonShimBlkVreg, ausVregTrim) { return }
            if !aus(0x2_3d2b_c430, 29, 2, auspllDCOEfuseSpare, rodcoEncapEfuse) { return }
            if !aus(0x2_3d2b_c430, 26, 3, auspllDCOEfuseSpare, rodcoBiasAdjustEfuse) { return }
            if !aus(0x2_3d2b_c434, 2, 2, auspllFracnCan, dllStartCapcode) { return }
            if !aus(0x2_3d2b_c430, 31, 3, auspllClkoutDTCVreg, dtcVregAdjust) { return }
            // Port 0 fuses this field the same width in both groups, so the flat
            // list happens to be harmless here. Port 1 is where it is not.
            if !aus(0x2_3d2b_c434, 4, 5, ausCommonShimBlkVreg, ausVregTrim) { return }
        } else if port == 1 {
            if !cio(0x2_3d2b_c438, 19, 6, cio3pllDCONCtrl, coarseBinEfuse0) { return }
            if !cio(0x2_3d2b_c438, 25, 6, cio3pllDCONCtrl, coarseBinEfuse1) { return }
            if !cio(0x2_3d2b_c438, 31, 1, cio3pllFracnCan, dllCalStartCapcode) { return }
            // the next three are a workaround for port 1, in m1n1's words, and
            // the comment is what fixes the group boundary here rather than a
            // guess from the register names
            if !cio(0x2_3d2b_c438, 14, 5, ausCommonShimBlkVreg, ausVregTrim) { return }
            if !cio(0x2_3d2b_c43c, 0, 1, cio3pllFracnCan, dllCalStartCapcode) { return }
            if !cio(0x2_3d2b_c43c, 1, 3, cio3pllDTCVreg, dtcVregAdjust) { return }
            if !aus(0x2_3d2b_c438, 7, 2, auspllDCOEfuseSpare, rodcoEncapEfuse) { return }
            if !aus(0x2_3d2b_c438, 4, 3, auspllDCOEfuseSpare, rodcoBiasAdjustEfuse) { return }
            if !aus(0x2_3d2b_c438, 12, 2, auspllFracnCan, dllStartCapcode) { return }
            if !aus(0x2_3d2b_c438, 9, 3, auspllClkoutDTCVreg, dtcVregAdjust) { return }
            // 4 bits where the CIO row above reads 5: this is the entry that
            // wins in a flat list and writes the trim as 0.
            if !aus(0x2_3d2b_c438, 14, 4, ausCommonShimBlkVreg, ausVregTrim) { return }
        }
    }

    // The registers the fuses land in, and the fields inside them.
    static let cio3pllDCONCtrl: UInt64 = 0x2a38
    static let coarseBinEfuse0: UInt32 = 0x0000_007f      // bits 6:0
    static let coarseBinEfuse1: UInt32 = 0x00fe_0000      // bits 23:17
    static let cio3pllFracnCan: UInt64 = 0x2aa4
    static let dllCalStartCapcode: UInt32 = 0x0006_0000   // bits 18:17
    static let cio3pllDTCVreg: UInt64 = 0x2a20
    static let dtcVregAdjust: UInt32 = 0x0001_c000        // bits 16:14
    static let ausCommonShimBlkVreg: UInt64 = 0x0a04
    static let ausVregTrim: UInt32 = 0x0000_007c         // bits 6:2
    static let auspllDCOEfuseSpare: UInt64 = 0x222c
    static let rodcoEncapEfuse: UInt32 = 0x0000_0600     // bits 10:9
    static let rodcoBiasAdjustEfuse: UInt32 = 0x0000_7000 // bits 14:12
    static let auspllFracnCan: UInt64 = 0x22a4
    static let dllStartCapcode: UInt32 = 0x0006_0000     // bits 18:17
    static let auspllClkoutDTCVreg: UInt64 = 0x2220

    /// Every ATC PHY the machine has. A port whose ADT node or tree alias is
    /// missing is skipped; a port that goes wrong is cleaned out and skipped.
    static func setATCPHY<E: MachineEnvironment>(_ builder: inout FDTBuilder, adt: ADT,
                                                environment: E) -> Bool {
        // The fuse addresses in `forEachFuse` are t8103's, absolute — m1n1 keys
        // its ATC fuse table off the SoC and only t8103's is ported. On any
        // other SoC those addresses point at a block that does not answer: on
        // t8152 the read raises a synchronous external abort and halts. So the
        // fuse pass runs only where its addresses are real; every other machine
        // takes the same "no fuse calibration" path the host does. This is
        // FDTDisplay's rule for its t8103-only table, applied to the fuses.
        let isT8103: Bool = {
            guard let chosen = adt.node(atPath: "/chosen"),
                  let chip = adt.property(chosen, "chip-id")?.u32 else { return false }
            return chip == 0x8103
        }()
        for port in 0..<maxPorts {
            var adtPath = NameBuffer("/arm-io/atc-phy")
            adtPath.appendDecimal(UInt64(port))
            var alias = NameBuffer("atcphy")
            alias.appendDecimal(UInt64(port))

            guard let source = adtPath.withBuffer({ adt.node(atPath: $0) }),
                  let node = alias.withBuffer({ builder.node(atPath: $0) }) else { continue }
            if !copy(&builder, adt, source, node, port: port,
                     fuseReadable: isT8103, environment: environment) {
                environment.warn("atcphy: no tunables; USB3 and Thunderbolt will not work")
                // Leave nothing half-written: USB2 still works without any of
                // this, and a partial list does not.
                forEachPropertyName { name in
                    _ = builder.deleteProperty(node, FDT.buf(name))
                }
            }
            builder.release(node)
        }
        return true
    }

    private static func copy<E: MachineEnvironment>(_ builder: inout FDTBuilder, _ adt: ADT,
                                                   _ source: ADT.Node, _ node: FDTBuilder.NodeRef,
                                                   port: Int, fuseReadable: Bool, environment: E) -> Bool {
        // The calibration first, which is where m1n1 has it. A port with no
        // table, a SoC whose fuse addresses we do not have (`fuseReadable` is
        // false unless this is t8103 — see setATCPHY), or a machine where the
        // block cannot be read at all — the host — gets no `common-a`, which is
        // what m1n1 does for a SoC it has no table for: warn, and carry on with
        // the tunables proper. Not reaching for the fuses at all is the point on
        // t8152, where the t8103 addresses raise an external abort.
        var ok = true
        var readable = fuseReadable
        if fuseReadable {
        forEachFuse(port: port) { address, bit, length, offset, mask, group in
            guard let low = environment.register32(at: address),
                  let high = environment.register32(at: address + 4) else {
                readable = false
                return false
            }
            guard bit + length <= 64 else { ok = false; return false }
            let word = (UInt64(high) << 32 | UInt64(low)) >> UInt64(bit)
            let bits = word & ((UInt64(1) << UInt64(length)) - 1)
            let value = Tunables.place(bits, in: mask)

            func emit(_ name: StaticString) -> Bool {
                let n = FDT.buf(name)
                return builder.appendU32(node, n, UInt32(truncatingIfNeeded: offset))
                    && builder.appendU32(node, n, mask)
                    && builder.appendU32(node, n, value)
            }
            // The flat list stays exactly as m1n1 writes it, bug and all, so
            // that a consumer which only knows that property sees no change.
            // The two beside it are the same triples split by group, which is
            // the only place the split still exists — see `FuseGroup`. A
            // consumer picks by mode, the way it already does for
            // `lane0-cio` / `lane0-usb` / `lane0-dp`; `common-a` was the one
            // property that mixed modes together.
            ok = emit("apple,tunable-common-a")
                && emit(group == .cio ? "apple,tunable-common-a-cio"
                                      : "apple,tunable-common-a-auspll")
            return ok
        }
        }
        guard ok else { return false }
        if !readable {
            // Nothing half-written, even here.
            _ = builder.deleteProperty(node, FDT.buf("apple,tunable-common-a"))
            _ = builder.deleteProperty(node, FDT.buf("apple,tunable-common-a-cio"))
            _ = builder.deleteProperty(node, FDT.buf("apple,tunable-common-a-auspll"))
            environment.note("atcphy: no fuse calibration available")
        }

        forEachGroup { adtName, treeName, regOffset, regSize, required in
            guard let list = adt.property(source, adtName) else {
                if required { ok = false }
                return ok
            }
            guard list.length % Tunables.atcEntrySize == 0 else { ok = false; return false }
            Tunables.forEachATC(list) { entry in
                // m1n1's three refusals, and they are about the driver's
                // window rather than about the values: a tunable that is not a
                // 32-bit aligned write inside the block does not belong to it.
                guard entry.sizeBytes == 4,
                      entry.offset % 4 == 0,
                      entry.offset + 4 <= regSize else { ok = false; return false }
                let at = UInt32(truncatingIfNeeded: entry.offset + regOffset)
                let mask = UInt32(truncatingIfNeeded: entry.mask)
                let value = UInt32(truncatingIfNeeded: entry.value)
                ok = append(&builder, node, treeName, at, mask, value)
                return ok
            }
            return ok
        }
        return ok
    }

    /// One triple, and the same triple again on `apple,tunable-common` when it
    /// belongs to `common-b`.
    ///
    /// m1n1 finishes `common-b` and then copies the whole property through a
    /// `malloc` to make `common` — the old name, kept for downstream drivers.
    /// Writing both as we go needs no buffer and produces the same bytes,
    /// which matters here because a 1 KB copy has nowhere to live.
    private static func append(_ builder: inout FDTBuilder, _ node: FDTBuilder.NodeRef,
                              _ name: StaticString, _ offset: UInt32, _ mask: UInt32,
                              _ value: UInt32) -> Bool {
        guard write(&builder, node, FDT.buf(name), offset, mask, value) else { return false }
        guard FDT.equals(FDT.buf(name), "apple,tunable-common-b") else { return true }
        return write(&builder, node, FDT.buf("apple,tunable-common"), offset, mask, value)
    }

    private static func write(_ builder: inout FDTBuilder, _ node: FDTBuilder.NodeRef,
                             _ name: UnsafeBufferPointer<UInt8>, _ offset: UInt32,
                             _ mask: UInt32, _ value: UInt32) -> Bool {
        builder.appendU32(node, name, offset)
            && builder.appendU32(node, name, mask)
            && builder.appendU32(node, name, value)
    }
}

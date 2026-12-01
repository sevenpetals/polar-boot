// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Where the Apple PCIe root complex is, read out of the ADT — the half of
// `PCIe.swift` that has no registers in it, so a host test can pin it against
// the fixture's ADT the way `DARTLayout` and `PMGRTable` are pinned.
//
// Only the t8103/t6000/t8112 shape (`APCIE_T81XX` in m1n1's src/pcie.c) is
// described. Its `reg` has six shared windows, then a fixed number per port:
//
//   0 ECAM   1 RC   2 PHY   3 PHY IP   4 AXI   5 fuses
//   then per port: config, LTSSM debug, PHY, PHY IP, [Intr2AXI]
//
// The J313's ADT has 21 entries: 6 + 3 ports × 5. m1n1 also knows t8122,
// t602x, t6031 and t8132, each with different offsets and extra steps; a
// controller of one of those compatibles is refused here, not guessed at.

struct PCIeLayout {
    enum Family { case t8103, t6000, t8112 }

    let node: ADT.Node
    let family: Family
    let configBase: UInt64      // ECAM; root port N's config space is at + N * 0x8000
    let rcBase: UInt64
    let phyBase: UInt64
    let phyIPBase: UInt64
    let axiBase: UInt64
    let fuseBase: UInt64
    let portCount: Int
    let regsPerPort: Int

    static let sharedRegs = 6

    /// Which of a port's `reg` entries is which.
    enum PortWindow: Int { case config = 0, ltssm = 1, phy = 2, phyIP = 3, intr2axi = 4 }

    var familyName: StaticString {
        switch family {
        case .t8103: return "apcie,t8103"
        case .t6000: return "apcie,t6000"
        case .t8112: return "apcie,t8112"
        }
    }

    static func discover(_ adt: ADT, armIO: ADT.Node) -> PCIeLayout? {
        guard let node = adt.node(atPath: "arm-io/apcie"),
              let compatible = adt.property(node, "compatible") else { return nil }
        let family: Family
        if compatible.containsString("apcie,t8103") { family = .t8103 }
        else if compatible.containsString("apcie,t6000") { family = .t6000 }
        else if compatible.containsString("apcie,t8112") { family = .t8112 }
        else { return nil }
        guard let ports = adt.property(node, "#ports")?.u32, ports > 0, ports <= 8,
              let reg = adt.property(node, "reg") else { return nil }
        let portRegs = reg.length / 16 - sharedRegs
        guard portRegs > 0, portRegs % Int(ports) == 0 else { return nil }
        func window(_ index: Int) -> UInt64? {
            adt.reg(node, index: index).map { adt.resolve($0.0, through: armIO) }
        }
        guard let config = window(0), let rc = window(1), let phy = window(2),
              let phyIP = window(3), let axi = window(4), let fuses = window(5) else { return nil }
        return PCIeLayout(node: node, family: family, configBase: config, rcBase: rc, phyBase: phy,
                          phyIPBase: phyIP, axiBase: axi, fuseBase: fuses, portCount: Int(ports),
                          regsPerPort: portRegs / Int(ports))
    }

    /// Whether the tree names a controller at all, of any generation — so a
    /// refusal can say "unsupported" rather than "none".
    static func hasController(_ adt: ADT) -> Bool { adt.node(atPath: "arm-io/apcie") != nil }

    /// One of a port's register windows, resolved through arm-io.
    func portWindow(_ adt: ADT, armIO: ADT.Node, port: Int, _ which: PortWindow) -> UInt64? {
        guard which.rawValue < regsPerPort else { return nil }
        return adt.reg(node, index: Self.sharedRegs + port * regsPerPort + which.rawValue)
            .map { adt.resolve($0.0, through: armIO) }
    }

    /// Root port `port`'s config space: bus 0, device `port`, in the ECAM.
    /// m1n1 advances a running pointer per *initialised* port instead, which
    /// is the same thing whenever the bridges present are 0..k — as they are
    /// on every machine it supports.
    func portConfig(_ port: Int) -> UInt64 { configBase + UInt64(port) << 15 }

    /// `/arm-io/apcie/pci-bridge<port>`, or nil when the tree has no such
    /// port — the J313 says `#ports 3` and carries only bridge 0.
    func bridge(_ adt: ADT, port: Int) -> ADT.Node? {
        var found: ADT.Node? = nil
        adt.forEachChild(node) { child in
            let name = adt.name(of: child)
            guard name.count == 11, name[10] == UInt8(ascii: "0") + UInt8(port) else { return true }
            let prefix: StaticString = "pci-bridge"
            let ok: Bool = prefix.withUTF8Buffer { prefix in
                for i in 0..<prefix.count where prefix[i] != name[i] { return false }
                return true
            }
            if ok { found = child; return false }
            return true
        }
        return found
    }

    /// The link speed a bridge asks for, m1n1's reading of it: a bridge that
    /// says 1 may be overridden by its device, whose property name is ad hoc
    /// (the 10 GbE part says `target-link-speed`, the SD reader
    /// `expected-link-speed`). nil when the bridge does not say.
    func maximumLinkSpeed(_ adt: ADT, bridge: ADT.Node) -> UInt32? {
        guard var speed = adt.property(bridge, "maximum-link-speed")?.u32 else { return nil }
        if speed == 1 {
            var first: ADT.Node? = nil
            adt.forEachChild(bridge) { first = $0; return false }
            if let device = first {
                if let t = adt.property(device, "target-link-speed")?.u32, t > 0 { speed = t }
                else if let e = adt.property(device, "expected-link-speed")?.u32, e > 0 { speed = e }
            }
        }
        return speed
    }

    /// Per-part PHY calibration, read a few bits at a time out of the fuse
    /// block and placed in the PHY IP's registers: (fuse register, PHY IP
    /// register, first fuse bit, first target bit, width). m1n1's
    /// `pcie_fuse_bits_*`, one table per SoC.
    static func forEachFuse(_ family: Family, _ body: (UInt64, UInt64, UInt32, UInt32, UInt32) -> Void) {
        switch family {
        case .t8103:
            body(0x0084, 0x6238, 4, 0, 6);   body(0x0084, 0x6220, 10, 14, 3); body(0x0084, 0x62a4, 13, 17, 2)
            body(0x0418, 0x522c, 27, 9, 2);  body(0x0418, 0x522c, 13, 12, 3); body(0x0418, 0x5220, 18, 14, 3)
            body(0x0418, 0x52a4, 21, 17, 2); body(0x0418, 0x522c, 23, 16, 5); body(0x0418, 0x5278, 23, 20, 3)
            body(0x0418, 0x5018, 31, 2, 1);  body(0x041c, 0x1204, 0, 2, 5)
        case .t6000:
            body(0x004c, 0x1004, 3, 2, 5);   body(0x0048, 0x522c, 26, 16, 5); body(0x0048, 0x522c, 29, 9, 2)
            body(0x0048, 0x522c, 26, 12, 3); body(0x0048, 0x522c, 26, 16, 5); body(0x0048, 0x52a4, 24, 17, 2)
            body(0x004c, 0x5018, 2, 3, 1);   body(0x0048, 0x50a4, 14, 17, 2); body(0x0048, 0x62a4, 14, 17, 2)
            body(0x0048, 0x6220, 8, 14, 3);  body(0x0048, 0x6238, 2, 0, 6)
        case .t8112:
            body(0x0490, 0x6238, 0, 0, 6);   body(0x0490, 0x6220, 6, 14, 3);  body(0x0490, 0x62a4, 12, 17, 2)
            body(0x0490, 0x5018, 14, 2, 1);  body(0x0490, 0x5220, 15, 14, 3); body(0x0490, 0x52a4, 18, 17, 2)
            body(0x0490, 0x5278, 20, 20, 3); body(0x0490, 0x522c, 23, 12, 3); body(0x0490, 0x522c, 26, 9, 2)
            body(0x0490, 0x522c, 28, 16, 4); body(0x0494, 0x522c, 0, 20, 1);  body(0x0494, 0x1204, 5, 2, 5)
        }
    }

    /// The tunable lists the sequence applies, in m1n1's order, and whether a
    /// missing one is a failure there (`tunables_apply_local` bails) or is
    /// skipped with a message (`adt_getprop` checked first). Controller-level
    /// lists live on `apcie`, port-level ones on the bridge.
    static func forEachControllerTunable(_ body: (StaticString, Bool) -> Void) {
        body("apcie-axi2af-tunables", false)
        body("apcie-common-tunables", false)
        body("apcie-phy-tunables", false)
        body("apcie-phy-ip-pll-tunables", true)
        body("apcie-phy-ip-auspma-tunables", true)
    }
    static func forEachPortTunable(_ body: (StaticString) -> Void) {
        body("apcie-config-tunables")
        body("pcie-rc-tunables")
        body("pcie-rc-gen3-shadow-tunables")
        body("pcie-rc-gen4-shadow-tunables")
    }
}

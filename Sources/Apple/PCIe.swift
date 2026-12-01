// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The Apple PCIe root complex, brought up the way m1n1's `pcie_init` does it
// before it jumps to a kernel.
//
// This is not a PCIe driver. Neither Linux's `pcie-apple` nor FreeBSD's
// `apple_pcie` initialises the root complex or the PHY: they expect the
// firmware to have powered `apcie`, applied Apple's tunables, started the PHY
// clocks, released PERST on each port and trained the link, and they take it
// from there. Under m1n1 that firmware is `pcie_init`; here it was nobody,
// which is why `pciconf -lv` came back empty under us and Wi-Fi (bwfm, behind
// port 0) never attached. The tree the kernel is given is identical either
// way — the difference is entirely the state of these registers.
//
// Where everything is comes from `PCIeLayout`, which the host tests pin
// against the fixture's ADT; this file is the register sequence, for the
// t8103 family only (see the layout for what is refused and why).

import _Volatile

enum PCIe {
    /// Set once the sequence has run to the end, so `boot` after `pcie init`
    /// does not run it twice — m1n1's `pcie_initialized`.
    nonisolated(unsafe) static var initialized = false

    // MARK: registers (m1n1's src/pcie.c)

    private static let phyCtrl: UInt64 = 0x000
    private static let phyCtrlCLK0REQ: UInt32 = 1 << 0
    private static let phyCtrlCLK1REQ: UInt32 = 1 << 1
    private static let phyCtrlCLK0ACK: UInt32 = 1 << 2
    private static let phyCtrlCLK1ACK: UInt32 = 1 << 3
    private static let phyCtrlReset: UInt32 = 1 << 7          // t8103 family
    private static let phyIFCtrl: UInt64 = 0x024
    private static let phyIFCtrlRun: UInt32 = 1 << 0

    private static let portLinkStatus: UInt64 = 0x208
    private static let portLinkUp: UInt32 = 1 << 0
    private static let portLinkBusy: UInt32 = 1 << 2
    private static let portLinkL2: UInt32 = 1 << 6
    private static let portAppClock: UInt64 = 0x800
    private static let portAppClockEnable: UInt32 = 1 << 0
    private static let portStatus: UInt64 = 0x804
    private static let portStatusRun: UInt32 = 1 << 0
    private static let portReset: UInt64 = 0x814
    private static let portResetDeassert: UInt32 = 1 << 0

    private static let capBase: UInt64 = 0x70                 // the PCIe capability
    private static let linkCap: UInt64 = 0x0c
    private static let linkCap2: UInt64 = 0x2c
    private static let linkControl2: UInt64 = 0x30
    private static let dbiReadOnlyWrite: UInt64 = 0x8bc
    private static let dbiReadOnlyWriteEnable: UInt32 = 1 << 0
    private static let dbiPortLinkControl: UInt64 = 0x710
    private static let dbiLinkWidthSpeedControl: UInt64 = 0x80c
    private static let dbiSpeedChange: UInt32 = 1 << 17

    // MARK: register helpers

    private static func reg32(_ a: UInt64) -> VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: UInt(a)) }
    private static func reg16(_ a: UInt64) -> VolatileMappedRegister<UInt16> { .init(unsafeBitPattern: UInt(a)) }
    private static func set32(_ a: UInt64, _ bits: UInt32) { let r = reg32(a); r.store(r.load() | bits) }
    private static func clear32(_ a: UInt64, _ bits: UInt32) { let r = reg32(a); r.store(r.load() & ~bits) }
    private static func mask32(_ a: UInt64, _ mask: UInt32, _ value: UInt32) {
        let r = reg32(a); r.store((r.load() & ~mask) | value)
    }
    private static func mask16(_ a: UInt64, _ mask: UInt16, _ value: UInt16) {
        let r = reg16(a); r.store((r.load() & ~mask) | value)
    }
    /// m1n1's `poll32`: true when `(reg & mask) == value` within the timeout.
    private static func poll32(_ a: UInt64, _ mask: UInt32, _ value: UInt32, microseconds: UInt64) -> Bool {
        let deadline = Timer.now &+ Timer.ticks(microseconds: microseconds)
        while true {
            if reg32(a).load() & mask == value { return true }
            if Timer.now >= deadline { return reg32(a).load() & mask == value }
        }
    }
    /// `FIELD_PREP`: shift a value up to the lowest set bit of its mask.
    private static func field(_ mask: UInt32, _ value: UInt32) -> UInt32 {
        value << UInt32(mask.trailingZeroBitCount) & mask
    }

    private static func fail(_ what: StaticString) -> Bool {
        Console.write("pcie: "); Console.writeLine(what); return false
    }

    /// One list of Apple's 24-byte tunables at a base, m1n1's
    /// `tunables_apply_local_addr`. `required` is whether a missing list fails
    /// the sequence, as it does there, or is skipped with a message.
    private static func apply(_ adt: ADT, _ from: ADT.Node, _ name: StaticString, at base: UInt64,
                              required: Bool = true) -> Bool {
        guard let property = adt.property(from, name), property.length % Tunables.wideEntrySize == 0 else {
            Console.write("pcie: no "); Console.writeLine(name)
            return !required
        }
        Tunables.apply(property, base: base)
        return true
    }

    // MARK: the sequence

    /// m1n1's `pcie_init_controller` for the t8103 family, in its order.
    /// Prints what m1n1 prints, so a console transcript reads the same.
    static func initialize(_ pcie: PCIeLayout, _ adt: ADT, armIO: ADT.Node, pmgr: PMGR) -> Bool {
        Console.write("pcie: Initializing ")
        switch pcie.family {
        case .t8103: Console.write("t8103")
        case .t6000: Console.write("t6000")
        case .t8112: Console.write("t8112")
        }
        Console.writeLine(" PCIe controller")
        Console.write("pcie: ADT uses "); Console.writeDecimal(UInt64(pcie.regsPerPort))
        Console.writeLine(" reg entries per port")

        // Power first: everything below is a register in a block that hangs
        // the fabric when read gated.
        guard pmgr.setPower(adt, pcie.node, on: true) else { return fail("Error enabling power for /arm-io/apcie") }

        guard apply(adt, pcie.node, "apcie-axi2af-tunables", at: pcie.axiBase, required: false) else { return false }
        reg32(pcie.rcBase + 0x4).store(0)                     // m1n1: "???", APCIE only
        guard apply(adt, pcie.node, "apcie-common-tunables", at: pcie.rcBase, required: false) else { return false }

        // The PHY: its tunables, both reference clocks, out of reset, running.
        guard apply(adt, pcie.node, "apcie-phy-tunables", at: pcie.phyBase, required: false) else { return false }
        set32(pcie.phyBase + phyCtrl, phyCtrlCLK0REQ)
        guard poll32(pcie.phyBase + phyCtrl, phyCtrlCLK0ACK, phyCtrlCLK0ACK, microseconds: 50_000)
        else { return fail("Timeout enabling PHY CLK0") }
        set32(pcie.phyBase + phyCtrl, phyCtrlCLK1REQ)
        guard poll32(pcie.phyBase + phyCtrl, phyCtrlCLK1ACK, phyCtrlCLK1ACK, microseconds: 50_000)
        else { return fail("Timeout enabling PHY CLK1") }
        clear32(pcie.phyBase + phyCtrl, phyCtrlReset)
        Timer.delay(microseconds: 1)
        set32(pcie.rcBase + phyIFCtrl, phyIFCtrlRun)
        Timer.delay(microseconds: 1)

        // This part's calibration, from the fuses into the PHY IP. The fuse
        // block answers 32-bit reads only.
        PCIeLayout.forEachFuse(pcie.family) { source, target, sourceBit, targetBit, width in
            let bits = (UInt32(1) << width) &- 1
            let fuse = (Tunables.read32(pcie.fuseBase + source) >> sourceBit) & bits
            mask32(pcie.phyIPBase + target, bits << targetBit, fuse << targetBit)
        }
        guard apply(adt, pcie.node, "apcie-phy-ip-pll-tunables", at: pcie.phyIPBase),
              apply(adt, pcie.node, "apcie-phy-ip-auspma-tunables", at: pcie.phyIPBase) else { return false }

        // Then each port that has a bridge node: its own tunables, its clock,
        // PERST released, wait for it to run and for the link to settle, then
        // the DesignWare core's link speed and width from the tree.
        for port in 0..<pcie.portCount {
            guard let bridge = pcie.bridge(adt, port: port) else { continue }
            Console.write("pcie: Initializing port "); Console.writeDecimal(UInt64(port)); Console.putByte(0x0a)
            guard let portBase = pcie.portWindow(adt, armIO: armIO, port: port, .config) else {
                return fail("Error getting a port's reg")
            }
            let config = pcie.portConfig(port)

            guard apply(adt, bridge, "apcie-config-tunables", at: portBase) else { return false }
            set32(portBase + portAppClock, portAppClockEnable)
            set32(portBase + portReset, portResetDeassert)                       // PERSTN
            guard poll32(portBase + portStatus, portStatusRun, portStatusRun, microseconds: 250_000)
            else { return fail("Port failed to come up") }
            guard poll32(portBase + portLinkStatus, portLinkBusy, 0, microseconds: 250_000)
            else { return fail("Port failed to become idle") }

            // The DesignWare core's read-only registers, made writable for
            // the tunables and the link parameters, then locked again.
            set32(config + dbiReadOnlyWrite, dbiReadOnlyWriteEnable)
            guard apply(adt, bridge, "pcie-rc-tunables", at: config),
                  apply(adt, bridge, "pcie-rc-gen3-shadow-tunables", at: config),
                  apply(adt, bridge, "pcie-rc-gen4-shadow-tunables", at: config) else { return false }

            if let maxSpeed = pcie.maximumLinkSpeed(adt, bridge: bridge) {
                Console.write("pcie: Port "); Console.writeDecimal(UInt64(port))
                Console.write(" max speed = "); Console.writeDecimal(UInt64(maxSpeed)); Console.putByte(0x0a)
                guard maxSpeed != 0 else { return fail("Invalid max-speed") }
                mask32(config + capBase + linkCap, 0xf, field(0xf, maxSpeed))
                mask32(config + capBase + linkCap2, 0x7e, field(0x7e, (1 << maxSpeed) &- 1))
                mask16(config + capBase + linkControl2, 0xf, UInt16(truncatingIfNeeded: maxSpeed))
                set32(config + dbiLinkWidthSpeedControl, dbiSpeedChange)
            }

            // One lane, which is every port of this family.
            mask32(config + dbiPortLinkControl, 0x3f << 16, field(0x3f << 16, 1))
            mask32(config + dbiLinkWidthSpeedControl, 0x1f << 8, field(0x1f << 8, 1))
            mask32(config + capBase + linkCap, 0x3f << 4, field(0x3f << 4, 1))
            clear32(config + dbiReadOnlyWrite, dbiReadOnlyWriteEnable)
            _ = reg32(portBase + portLinkStatus).load()
        }

        Console.writeLine("pcie: Initialized controller 0")
        return true
    }

    // MARK: status

    /// What the controller looks like now. Reads registers only when the
    /// power manager says the block is on: an unpowered read hangs.
    static func describe(_ pcie: PCIeLayout, _ adt: ADT, armIO: ADT.Node, pmgr: PMGR) {
        Console.write("  apcie   "); Console.write(pcie.familyName)
        Console.write("  ecam "); Console.writeHex(pcie.configBase, digits: 10)
        Console.write("  rc "); Console.writeHex(pcie.rcBase, digits: 10)
        Console.write("  "); Console.writeDecimal(UInt64(pcie.portCount)); Console.writeLine(" ports")
        Console.write("  power   ")
        switch pmgr.isPowered(adt, pcie.node) {
        case .some(true): Console.writeLine("on")
        case .some(false): Console.writeLine("off  (`pcie init` brings it up)"); return
        case nil: Console.writeLine("unknown  (no gates of its own); not reading registers"); return
        }
        Console.write("  init    "); Console.writeLine(initialized ? "done by us" : "not run by us")
        for port in 0..<pcie.portCount {
            guard pcie.bridge(adt, port: port) != nil,
                  let portBase = pcie.portWindow(adt, armIO: armIO, port: port, .config) else { continue }
            let status = reg32(portBase + portStatus).load()
            let link = reg32(portBase + portLinkStatus).load()
            Console.write("  port "); Console.writeDecimal(UInt64(port))
            Console.write("  "); Console.write(status & portStatusRun != 0 ? "running" : "stopped")
            Console.write("  link "); Console.write(link & portLinkUp != 0 ? "up" : "down")
            if link & portLinkBusy != 0 { Console.write(" busy") }
            if link & portLinkL2 != 0 { Console.write(" L2") }
            // The root port's own config space is DesignWare DBI behind the
            // port's application clock; Linux enables that clock before its
            // first config access, so it is not read here until it is on.
            if reg32(portBase + portAppClock).load() & portAppClockEnable != 0 {
                let id = reg32(pcie.portConfig(port)).load()
                Console.write("  root port "); Console.writeHex(UInt64(id & 0xffff), digits: 4)
                Console.write(":"); Console.writeHex(UInt64(id >> 16), digits: 4, prefix: false)
            } else {
                Console.write("  app clock off")
            }
            Console.putByte(0x0a)
        }
    }

    // MARK: the one entry point a boot uses

    /// Bring the root complex up if this machine has one we know, once.
    /// Quiet on a machine without an Apple tree (QEMU); says why on one whose
    /// controller is a generation this does not handle.
    @discardableResult
    static func bringUp() -> Bool {
        if initialized { return true }
        guard let adt = Platform.adt, let armIO = Platform.armIO else { return false }
        guard let pmgr = Platform.pmgr else { return fail("no power manager; leaving PCIe alone") }
        guard let pcie = PCIeLayout.discover(adt, armIO: armIO) else {
            if PCIeLayout.hasController(adt) { _ = fail("/arm-io/apcie is a generation this does not bring up") }
            return false
        }
        initialized = initialize(pcie, adt, armIO: armIO, pmgr: pmgr)
        return initialized
    }
}

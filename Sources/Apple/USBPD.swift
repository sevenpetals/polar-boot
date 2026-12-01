// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The USB-C PD controllers (Apple "ACE", TI SN2012 on t8142) over SPMI, for
// the one thing a boot loader needs from them: VBUS on the ports, so a device
// plugged into a host-mode port has power to enumerate with.
//
// mBoot leaves every ACE in a system power state where it will not source
// VBUS; macOS's driver, FreeBSD's apple_hpm and Apple's own factory
// diagnostics all start the same way. The diagnostics' per-model
// `startup.nsh` is the reference and it is two lines per port:
//
//     ace --pick ATC0 ; ace --4cc SSPS --txdata "0x0" ; ace --write 0x47 0x3
//
// (SSPS = system power state, data 0x00 = S0; then register 0x47 <- 0x03,
// logged as "enableVbus"). Without it a hot-plugged adapter's LED stays dark
// on the J813 under polar-boot and m1n1, and lights the moment FreeBSD's hpm
// has sent SSPS.
//
// The register path is the ACE's "IECS" window over SPMI, as apple_hpm.c
// does it: a register-0 write selects a register, +0x1f is its length, +0x20
// the read window, +0xa0 the write window, 16 bytes per transaction. The
// SPMI controller is `nub-spmi-a0` (gen 4: STATUS 0x200, CMD 0x210, REPLY
// 0x220, RX_EMPTY bit 30, TX_EMPTY bit 14 — m1n1 src/spmi.c regs_gen4).

import _Volatile

enum USBPD {
    // MARK: - SPMI, gen 4

    private static let statusOffset: UInt64 = 0x200
    private static let cmdOffset: UInt64 = 0x210
    private static let replyOffset: UInt64 = 0x220
    private static let rxEmpty: UInt32 = 1 << 30
    private static let cmdActive: UInt32 = 1 << 15
    private static let replyAck: UInt32 = 1 << 15
    private static let maxTransfer = 16

    private static func reg32(_ a: UInt64) -> VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: UInt(a)) }

    struct Bus {
        let base: UInt64

        private func status() -> UInt32 { reg32(base + statusOffset).load() }
        private func drain() {
            for _ in 0..<32 {
                if status() & rxEmpty != 0 { return }
                _ = reg32(base + replyOffset).load()
            }
        }
        private func waitRX() -> Bool {
            for _ in 0..<2000 {                          // 200 ms
                if status() & rxEmpty == 0 { return true }
                Timer.delay(microseconds: 100)
            }
            return false
        }

        /// One transaction: the command word, the payload, then the reply
        /// header and up to `rx.count` bytes of reply. Returns the header, or
        /// nil when nothing came back.
        func raw(usid: UInt8, opcode: UInt8, extra: UInt16,
                 tx: UnsafeBufferPointer<UInt8>, rx: UnsafeMutableBufferPointer<UInt8>) -> UInt32? {
            drain()
            let cmd = reg32(base + cmdOffset)
            cmd.store(UInt32(extra) << 16 | cmdActive | UInt32(usid) << 8 | UInt32(opcode))
            var i = 0
            while i < tx.count {
                var word: UInt32 = 0
                for j in 0..<4 where i + j < tx.count { word |= UInt32(tx[i + j]) << (8 * UInt32(j)) }
                cmd.store(word); i += 4
            }
            guard waitRX() else { return nil }
            let header = reg32(base + replyOffset).load()
            var got = 0
            while got < rx.count {
                if status() & rxEmpty != 0 { break }
                let word = reg32(base + replyOffset).load()
                for j in 0..<4 where got + j < rx.count { rx[got + j] = UInt8(truncatingIfNeeded: word >> (8 * UInt32(j))) }
                got += 4
            }
            drain()
            if got < rx.count { return nil }
            return header
        }

        func extRead(usid: UInt8, addr: UInt8, into rx: UnsafeMutableBufferPointer<UInt8>) -> Bool {
            guard rx.count >= 1, rx.count <= maxTransfer else { return false }
            let none = UnsafeBufferPointer<UInt8>(start: nil, count: 0)
            return raw(usid: usid, opcode: 0x20 | UInt8(rx.count - 1), extra: UInt16(addr), tx: none, rx: rx) != nil
        }
        func extWrite(usid: UInt8, addr: UInt8, _ tx: UnsafeBufferPointer<UInt8>) -> Bool {
            guard tx.count >= 1, tx.count <= maxTransfer else { return false }
            let none = UnsafeMutableBufferPointer<UInt8>(start: nil, count: 0)
            guard let h = raw(usid: usid, opcode: 0x00 | UInt8(tx.count - 1), extra: UInt16(addr), tx: tx, rx: none) else { return false }
            return h & replyAck != 0
        }
        func reg0Write(usid: UInt8, _ value: UInt8) -> Bool {
            let none = UnsafeBufferPointer<UInt8>(start: nil, count: 0)
            let noneM = UnsafeMutableBufferPointer<UInt8>(start: nil, count: 0)
            guard let h = raw(usid: usid, opcode: 0x80 | (value & 0x7f), extra: UInt16(value & 0x7f) << 8,
                              tx: none, rx: noneM) else { return false }
            return h & replyAck != 0
        }
    }

    // MARK: - the ACE register window

    private static let iecsSelect: UInt8 = 0x00
    private static let iecsSelectBusy: UInt8 = 0x80
    private static let iecsLength: UInt8 = 0x1f
    private static let iecsReadData: UInt8 = 0x20
    private static let iecsWriteData: UInt8 = 0xa0
    private static let cmd1: UInt8 = 0x08
    private static let data1: UInt8 = 0x09
    private static let modeReg: UInt8 = 0x03
    private static let statusReg: UInt8 = 0x1a
    private static let dataStatusReg: UInt8 = 0x5f
    private static let vbusReg: UInt8 = 0x47          // the factory's "enableVbus" register
    private static let cmdInvalid: UInt32 = 0x444d_4321  // "!CMD"

    /// Select an ACE register and wait until the controller reads it back.
    private static func select(_ bus: Bus, usid: UInt8, reg: UInt8) -> Bool {
        guard bus.reg0Write(usid: usid, reg) else { return false }
        var v: UInt8 = 0
        for _ in 0..<200 {
            let ok = withUnsafeMutablePointer(to: &v) { p in
                bus.extRead(usid: usid, addr: iecsSelect, into: UnsafeMutableBufferPointer(start: p, count: 1))
            }
            guard ok else { return false }
            if v == reg { return true }
            if v & ~iecsSelectBusy != reg { _ = bus.reg0Write(usid: usid, reg) }
            Timer.delay(microseconds: 1000)
        }
        return false
    }

    /// Read up to `into.count` bytes of an ACE register; returns how many the
    /// register has, or nil.
    static func aceRead(_ bus: Bus, usid: UInt8, reg: UInt8, into: UnsafeMutableBufferPointer<UInt8>) -> Int? {
        guard select(bus, usid: usid, reg: reg) else { return nil }
        var len: UInt8 = 0
        let ok = withUnsafeMutablePointer(to: &len) { p in
            bus.extRead(usid: usid, addr: iecsLength, into: UnsafeMutableBufferPointer(start: p, count: 1))
        }
        guard ok else { return nil }
        let n = min(into.count, Int(len))
        var off = 0
        while off < n {
            let chunk = min(maxTransfer, n - off)
            let slice = UnsafeMutableBufferPointer(rebasing: into[off..<(off + chunk)])
            guard bus.extRead(usid: usid, addr: iecsReadData &+ UInt8(off), into: slice) else { return nil }
            off += chunk
        }
        return Int(len)
    }

    static func aceWrite(_ bus: Bus, usid: UInt8, reg: UInt8, _ data: UnsafeBufferPointer<UInt8>) -> Bool {
        guard select(bus, usid: usid, reg: reg) else { return false }
        var off = 0
        while off < data.count {
            let chunk = min(maxTransfer, data.count - off)
            let slice = UnsafeBufferPointer(rebasing: data[off..<(off + chunk)])
            guard bus.extWrite(usid: usid, addr: iecsWriteData &+ UInt8(off), slice) else { return false }
            off += chunk
        }
        return true
    }

    private static func read4(_ bus: Bus, usid: UInt8, reg: UInt8) -> UInt32? {
        var b: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
        let got = withUnsafeMutableBytes(of: &b) { raw -> Int? in
            aceRead(bus, usid: usid, reg: reg, into: raw.bindMemory(to: UInt8.self))
        }
        guard got != nil else { return nil }
        return UInt32(b.0) | UInt32(b.1) << 8 | UInt32(b.2) << 16 | UInt32(b.3) << 24
    }

    /// A 4CC command with optional data: DATA1, then CMD1, then poll CMD1
    /// until it reads zero ("!CMD" is a rejection).
    static func command(_ bus: Bus, usid: UInt8, _ fourCC: StaticString, data: UnsafeBufferPointer<UInt8>) -> Bool {
        if data.count > 0, !aceWrite(bus, usid: usid, reg: data1, data) { return false }
        let sent = fourCC.withUTF8Buffer { aceWrite(bus, usid: usid, reg: cmd1, $0) }
        guard sent else { return false }
        for _ in 0..<200 {
            guard let st = read4(bus, usid: usid, reg: cmd1) else { return false }
            if st == cmdInvalid { Console.write("  ace: command rejected (!CMD)\n"); return false }
            if st == 0 { return true }
            Timer.delay(microseconds: 5000)
        }
        Console.writeLine("  ace: command timed out")
        return false
    }

    // MARK: - the ports

    private static func hasPrefix(_ b: UnsafeBufferPointer<UInt8>, _ prefix: StaticString) -> Bool {
        prefix.withUTF8Buffer { p in
            guard b.count >= p.count else { return false }
            for i in 0..<p.count where b[i] != p[i] { return false }
            return true
        }
    }

    /// The bus and every ACE on it, from `/arm-io/nub-spmi-a0`.
    static func bus() -> (Bus, ADT, ADT.Node)? {
        guard let adt = Platform.adt, let armIO = Platform.armIO,
              let node = adt.node(atPath: "/arm-io/nub-spmi-a0"),
              let (addr, _) = adt.reg(node, index: 0) else { return nil }
        guard let gen = adt.property(node, "gen")?.u32(at: 0), gen == 4 else {
            Console.writeLine("usbpd: nub-spmi-a0 is not SPMI gen 4; only gen 4 is known here")
            return nil
        }
        return (Bus(base: adt.resolve(addr, through: armIO)), adt, node)
    }

    // MARK: - the controllers

    /// Run `body` for every `usbc,*` child of the SPMI bus, with its USID and
    /// the ADT connector number it serves. Stops when `body` returns false.
    static func forEachController(_ body: (Bus, UInt8, UInt32) -> Bool) {
        guard let (bus, adt, node) = bus() else {
            Console.writeLine("usbpd: no /arm-io/nub-spmi-a0 in the tree"); return
        }
        adt.forEachChild(node) { child in
            // `compatible` is "usbc,sn201202x,spmi" on the J813; match the
            // family by prefix so the next part number is not a silent skip.
            guard let compat = adt.property(child, "compatible"), hasPrefix(compat.bytes, "usbc,"),
                  let usid = adt.property(child, "reg")?.u32(at: 0) else { return true }
            let port = adt.property(child, "port-number")?.u32(at: 0) ?? 0
            return body(bus, UInt8(truncatingIfNeeded: usid), port)
        }
    }

    /// The USID that serves an ADT connector number, or nil.
    ///
    /// Not unique on the J813: `hpm0` (usid 0x0c, "left-front") and `hpm5`
    /// (usid 0x08, no data connection — MagSafe) both claim port-number 1, so
    /// the first with a data connection wins and, failing that, the first at
    /// all. `hpm1` (0x0a) is port 2.
    static func controller(for connector: UInt32) -> (Bus, UInt8)? {
        var first: (Bus, UInt8)? = nil
        var withData: (Bus, UInt8)? = nil
        forEachController { bus, usid, port in
            guard port == connector else { return true }
            if first == nil { first = (bus, usid) }
            if let d = read4(bus, usid: usid, reg: dataStatusReg), d & 1 != 0 {
                withData = (bus, usid); return false
            }
            return true
        }
        return withData ?? first
    }

    // MARK: - by USID (DP alt mode)

    private static let systemPowerReg: UInt8 = 0x20

    /// Is there a `usbc,*` controller at `usid` on the bus?
    static func hasController(usid wanted: UInt8) -> Bool {
        var found = false
        forEachController { _, usid, _ in
            if usid == wanted { found = true; return false }
            return true
        }
        return found
    }

    /// STATUS (0x1a) and DATA_STATUS (0x5f) of the controller at `usid`.
    static func dpStatus(usid: UInt8) -> (status: TypeCStatus, data: TypeCDataStatus)? {
        guard let (bus, _, _) = bus(),
              let st = read4(bus, usid: usid, reg: statusReg),
              let d = read4(bus, usid: usid, reg: dataStatusReg) else { return nil }
        return (TypeCStatus(st), TypeCDataStatus(d))
    }

    /// iBoot leaves the SN2012s asleep; DP alt mode needs S0. Sends SSPS(0)
    /// only when the system power state (0x20) is not already 0. True when
    /// the controller is in S0 afterwards.
    static func wakeToS0(usid: UInt8, verbose: Bool = true) -> Bool {
        guard let (bus, _, _) = bus(), let ps = read4(bus, usid: usid, reg: systemPowerReg) else { return false }
        if ps & 0xff == 0 { return true }
        let zero: [UInt8] = [0]
        let ok = zero.withUnsafeBufferPointer { command(bus, usid: usid, "SSPS", data: $0) }
        let after = read4(bus, usid: usid, reg: systemPowerReg) ?? 0xff
        if verbose {
            Console.write("  ace "); Console.writeHex(UInt64(usid), digits: 2)
            Console.write(": SSPS S0 (was "); Console.writeHex(UInt64(ps & 0xff), digits: 2)
            Console.write(", now "); Console.writeHex(UInt64(after & 0xff), digits: 2); Console.writeLine(")")
        }
        return ok && after & 0xff == 0
    }

    // MARK: - status and roles

    /// `TPS_STATUS` for a connector: bit 0 plug present, bit 5 source, bit 6 DFP.
    static func status(connector: UInt32) -> UInt32? {
        guard let (bus, usid) = controller(for: connector) else { return nil }
        return read4(bus, usid: usid, reg: statusReg)
    }

    private static func writeRole(_ st: UInt32) {
        Console.write(st & 1 != 0 ? " plug" : " empty")
        Console.write(st & (1 << 5) != 0 ? " source" : " sink")
        Console.write(st & (1 << 6) != 0 ? " DFP (host)" : " UFP (device)")
    }

    /// Ask the controller to take the host data role (TI 4CC "SWDF"), which is
    /// what a USB-C port needs before a device on it can enumerate.
    ///
    /// Apple's factory scripts never do this — their USB tests drive the Mac as
    /// a *device* (`usbloopback`), so `SSPS` + the VBUS register is all they
    /// need. Host mode has no factory reference; this follows FreeBSD's
    /// `apple_hpm.c:hpm_swap_to_dfp`: skip when there is no plug or the port is
    /// already DFP, and treat a refusal by the partner as information, not an
    /// error.
    @discardableResult
    static func swapToDFP(connector: UInt32, verbose: Bool = true) -> Bool {
        guard let (bus, usid) = controller(for: connector), let st = read4(bus, usid: usid, reg: statusReg)
        else { return false }
        if st & 1 == 0 {
            if verbose { Console.writeLine("    no plug, not swapping") }
            return false
        }
        if st & (1 << 6) != 0 {
            if verbose { Console.writeLine("    already DFP") }
            return true
        }
        let sent = command(bus, usid: usid, "SWDF", data: UnsafeBufferPointer(start: nil, count: 0))
        let after = read4(bus, usid: usid, reg: statusReg) ?? st
        if verbose {
            Console.write("    SWDF "); Console.write(sent ? "accepted" : "not accepted")
            Console.write(" ->"); writeRole(after); Console.putByte(0x0a)
        }
        return after & (1 << 6) != 0
    }

    // MARK: - the factory recipe

    /// The VBUS recipe every Mac's factory diagnostics run at startup, from
    /// `Diags/Scripts/<model>/startup.nsh`, logged there as `enableVbus.log`:
    ///
    ///     ace --pick ATCn ; ace --4cc SSPS --txdata "0x0" ; ace --write 0x47 0x3
    ///
    /// SSPS with data 0 is system power state S0; register 0x47 then enables
    /// the VBUS switch. Without it a bus-powered device plugged into a port
    /// gets no power at all under a bare loader — mBoot leaves every SN2012 in
    /// a state where it will not source VBUS, and neither m1n1 nor U-Boot has
    /// any SPMI at all.
    ///
    /// `connector` 0 means every controller. Follows with the data-role swap,
    /// which the factory does not need and a host does.
    @discardableResult
    static func enableVBUS(connector: UInt32 = 0, verbose: Bool = true) -> Int {
        var done = 0
        forEachController { bus, usid, port in
            guard connector == 0 || port == connector else { return true }
            Console.write("  ace usid "); Console.writeHex(UInt64(usid), digits: 2)
            Console.write(" port "); Console.writeDecimal(UInt64(port))
            var mode: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
            let got = withUnsafeMutableBytes(of: &mode) { aceRead(bus, usid: usid, reg: modeReg, into: $0.bindMemory(to: UInt8.self)) }
            guard got != nil else { Console.writeLine("  does not answer"); return true }
            Console.write(" mode "); Console.putByte(mode.0); Console.putByte(mode.1); Console.putByte(mode.2); Console.putByte(mode.3)
            var s0: UInt8 = 0x00
            let ssps = withUnsafePointer(to: &s0) { command(bus, usid: usid, "SSPS", data: UnsafeBufferPointer(start: $0, count: 1)) }
            Console.write(ssps ? "  SSPS(S0) ok" : "  SSPS failed")
            var three: UInt8 = 0x03
            let en = withUnsafePointer(to: &three) { aceWrite(bus, usid: usid, reg: vbusReg, UnsafeBufferPointer(start: $0, count: 1)) }
            Console.write(en ? "  0x47<-3 ok" : "  0x47 write failed")
            if let st = read4(bus, usid: usid, reg: statusReg) {
                Console.write("  status "); Console.writeHex(UInt64(st), digits: 8)
                writeRole(st)
            }
            Console.putByte(0x0a)
            if ssps && en { done += 1 }
            return true
        }
        // A port that is UFP will never see a device, whatever the PHY does.
        if connector != 0 { swapToDFP(connector: connector, verbose: verbose) }
        return done
    }

    // MARK: - the console's equivalent of Apple's `ace` tool

    /// Print every controller's mode, status and data status.
    static func dump() {
        forEachController { bus, usid, port in
            Console.write("  ace usid "); Console.writeHex(UInt64(usid), digits: 2)
            Console.write(" port "); Console.writeDecimal(UInt64(port))
            if let st = read4(bus, usid: usid, reg: statusReg) {
                Console.write("  status "); Console.writeHex(UInt64(st), digits: 8)
                writeRole(st)
            } else {
                Console.write("  does not answer")
            }
            if let d = read4(bus, usid: usid, reg: dataStatusReg) {
                Console.write("  data "); Console.writeHex(UInt64(d), digits: 8)
                if d & 1 != 0 { Console.write(" connected") }
                if d & (1 << 4) != 0 { Console.write(" USB2") }
                if d & (1 << 5) != 0 { Console.write(" USB3") }
            }
            Console.putByte(0x0a)
            return true
        }
    }

    /// Read one ACE register and print it, as `ace --read`.
    @discardableResult
    static func showRegister(connector: UInt32, reg: UInt8) -> Bool {
        guard let (bus, usid) = controller(for: connector) else { return false }
        var buffer = (UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0))
        let length = withUnsafeMutableBytes(of: &buffer) {
            aceRead(bus, usid: usid, reg: reg, into: $0.bindMemory(to: UInt8.self))
        }
        guard let n = length else { Console.writeLine("  read failed"); return false }
        Console.write("  reg "); Console.writeHex(UInt64(reg), digits: 2)
        Console.write(" len "); Console.writeDecimal(UInt64(n)); Console.write(": ")
        withUnsafeBytes(of: &buffer) { raw in
            for i in 0..<min(n, raw.count) {
                Console.writeHex(UInt64(raw[i]), digits: 2, prefix: false); Console.putByte(0x20)
            }
        }
        Console.putByte(0x0a)
        return true
    }

    /// Write bytes to an ACE register, as `ace --write`.
    @discardableResult
    static func writeRegister(connector: UInt32, reg: UInt8, _ data: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let (bus, usid) = controller(for: connector) else { return false }
        return aceWrite(bus, usid: usid, reg: reg, data)
    }

    /// Send a four-character command, as `ace --4cc`.
    @discardableResult
    static func send(connector: UInt32, fourCC: UnsafeBufferPointer<UInt8>,
                     data: UnsafeBufferPointer<UInt8>) -> Bool {
        guard fourCC.count == 4, let (bus, usid) = controller(for: connector) else { return false }
        if data.count > 0, !aceWrite(bus, usid: usid, reg: data1, data) { return false }
        guard aceWrite(bus, usid: usid, reg: cmd1, fourCC) else { return false }
        for _ in 0..<200 {
            guard let st = read4(bus, usid: usid, reg: cmd1) else { return false }
            if st == cmdInvalid { Console.writeLine("  ace: command rejected (!CMD)"); return false }
            if st == 0 { return true }
            Timer.delay(microseconds: 5000)
        }
        Console.writeLine("  ace: command timed out")
        return false
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Apple mailbox ("ASC"): two queues of 64-bit messages between us and a
// coprocessor, each message tagged with an endpoint number. Register layout
// follows m1n1's src/asc.c — the CPU control register sits at the node's
// `reg`, the mailbox itself 0x8000 further on. ascwrap-v8 (t8152) moved the
// mailbox into a 128-byte message-box block elsewhere; `messageBox` is set
// for those and ASCLayout.swift says where it is and what is in it.

import _Volatile

struct ASC {
    let cpuBase: UInt
    /// ascwrap-v8: the message-box block. nil for the m1n1 layout.
    var messageBox: UInt? = nil
    var mailboxBase: UInt { messageBox ?? cpuBase + 0x8000 }

    private func reg32(_ addr: UInt) -> VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: addr) }
    private func reg64(_ addr: UInt) -> VolatileMappedRegister<UInt64> { .init(unsafeBitPattern: addr) }

    private static let cpuControl: UInt = 0x44
    private static let cpuStatus: UInt = 0x48
    private static let cpuControlStart: UInt32 = 0x10
    private static let hostToDeviceControl: UInt = 0x110
    private static let hostToDeviceSend0: UInt = 0x800
    private static let hostToDeviceSend1: UInt = 0x808
    private static let deviceToHostControl: UInt = 0x114
    private static let deviceToHostRecv0: UInt = 0x830
    private static let deviceToHostRecv1: UInt = 0x838
    private static let controlFull: UInt32 = 1 << 16
    private static let controlEmpty: UInt32 = 1 << 17

    static func discover(_ adt: ADT, armIO: ADT.Node, node: ADT.Node) -> ASC? {
        guard let (reg, _) = adt.reg(node) else { return nil }
        var asc = ASC(cpuBase: UInt(adt.resolve(reg, through: armIO)))
        if adt.property(node, "compatible")?.containsString("iop,ascwrap-v8") == true {
            guard let (reg2, _) = adt.reg(node, index: 2) else { return nil }
            // These are the string "true" on some nodes and a u32 on others.
            func flag(_ name: StaticString) -> Bool {
                guard let p = adt.property(node, name) else { return false }
                return p.containsString("true") || (p.length == 4 && p.u32 != 0)
            }
            asc.messageBox = UInt(ASCLayout.messageBox(
                reg2: adt.resolve(reg2, through: armIO),
                usingPostOffice: flag("msgbox-using-postoffice"), usingAlias: flag("msgbox-using-alias"),
                number: adt.property(node, "msgbox-mailbox-num")?.u32 ?? 0))
        }
        return asc
    }

    private var boxStatus: UInt32 { reg32(mailboxBase + ASCLayout.status).load() }

    /// Has the coprocessor's CPU been released from reset?
    var isRunning: Bool { reg32(cpuBase + Self.cpuControl).load() & Self.cpuControlStart != 0 }

    func start() {
        let r = reg32(cpuBase + Self.cpuControl)
        r.store(r.load() | Self.cpuControlStart)
    }
    func stop() {
        let r = reg32(cpuBase + Self.cpuControl)
        r.store(r.load() & ~Self.cpuControlStart)
    }

    var canSend: Bool {
        if messageBox != nil { return ASCLayout.transmitFree(boxStatus) != 0 }
        return reg32(mailboxBase + Self.hostToDeviceControl).load() & Self.controlFull == 0
    }
    var canReceive: Bool {
        if messageBox != nil { return ASCLayout.waiting(boxStatus) != 0 }
        return reg32(mailboxBase + Self.deviceToHostControl).load() & Self.controlEmpty == 0
    }

    /// Queue one message. False if the mailbox stayed full.
    @discardableResult
    func send(_ message: UInt64, endpoint: UInt8, timeoutMilliseconds: UInt64 = 200) -> Bool {
        let deadline = Timer.now &+ Timer.ticks(milliseconds: timeoutMilliseconds)
        while !canSend {
            if Timer.now > deadline { return false }
        }
        CPU.dsb()
        // Two 64-bit stores, the second committing; a 16-byte stp is
        // dropped on the v8 block's nGnRnE mapping.
        let b = mailboxBase
        let (w0, w1) = messageBox != nil ? (ASCLayout.transmit0, ASCLayout.transmit1)
                                          : (Self.hostToDeviceSend0, Self.hostToDeviceSend1)
        reg64(b + w0).store(message)
        reg64(b + w1).store(UInt64(endpoint))
        return true
    }

    func receive() -> (message: UInt64, endpoint: UInt8)? {
        guard canReceive else { return nil }
        let (r0, r1) = messageBox != nil ? (ASCLayout.receive0, ASCLayout.receive1)
                                          : (Self.deviceToHostRecv0, Self.deviceToHostRecv1)
        let m = reg64(mailboxBase + r0).load()
        let e = reg64(mailboxBase + r1).load()
        CPU.dmb()
        return (m, UInt8(truncatingIfNeeded: e))
    }

    func receive(timeoutMilliseconds: UInt64) -> (message: UInt64, endpoint: UInt8)? {
        let deadline = Timer.now &+ Timer.ticks(milliseconds: timeoutMilliseconds)
        while Timer.now < deadline {
            if let m = receive() { return m }
        }
        return nil
    }

    func describe() {
        Console.write(messageBox != nil ? "  message box at " : "  mailbox at ")
        Console.writeHex(UInt64(mailboxBase), digits: 10)
        if messageBox != nil { Console.write(", status "); Console.writeHex(UInt64(boxStatus), digits: 8) }
        Console.write("  cpu "); Console.write(isRunning ? "running" : "stopped")
        // ascwrap-v8 does not decode the CPU status word: reading ASC + 0x48
        // on the M6's SMC is a synchronous external abort (2026-10-09).
        if messageBox == nil {
            Console.write(", status "); Console.writeHex(UInt64(reg32(cpuBase + Self.cpuStatus).load()), digits: 4)
        }
        Console.putByte(0x0a)
        Console.write("  send "); Console.write(canSend ? "ready" : "full")
        Console.write(", receive "); Console.writeLine(canReceive ? "has a message" : "empty")
    }
}

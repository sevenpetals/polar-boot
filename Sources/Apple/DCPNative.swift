// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// A DCP AFK endpoint in native framing (AFKNative), the live side: it opens
// every service the firmware publishes, answers the firmware's calls, and
// matches the replies to the AP's commands by tag. It never reads the
// mailbox itself — the DCP routes each mailbox word to it (`mailbox`), so the
// IOMFB link and every endpoint on the shared ASC keep their messages.
//
// Calls on ep 0x2a (dcpdptx-port) are the link-training apcalls: DPTXPort
// answers them and the PHY work they ask for runs on `typec` before the reply
// goes back. Every other endpoint gets the echo reply FreeBSD's
// apple_dcp_generic_call gives (status 0, request echoed).
//
// Native AFK / DPTX bring-up path for DCPEXT0/1. Verified on M6.

final class DCPNativeEndpoint {
    let afk: AFK
    /// Published services: channel and name (up to 32 bytes).
    private(set) var services: [(channel: UInt16, name: [UInt8])] = []
    /// ep 0x2a only: the link-training answers, and the PHY behind them.
    var dptx: DPTXPort? = nil
    var typec: TypeCDP? = nil
    /// The HDMI path's PHY: the internal dptx-phy instead of an ATC PHY.
    var dptxPhy: DPTXPhy? = nil
    var tracing = true
    /// Started in classic framing (ep 0x24, as FreeBSD opens it): its
    /// entries are classic EPIC. The AP never calls it, but the firmware's
    /// calls and notifications on it are answered (echo / ack), as
    /// FreeBSD's apple_dcp_generic_call does — left unanswered, a firmware
    /// that waits on one stalls.
    var classic = false
    private let echo: DPTXPort = { let p = DPTXPort(); p.echoOnly = true; return p }()
    private var classicSeq: UInt16 = 0

    private var tag: UInt8 = 0
    private var awaited: Int = -1                 // tag of the outstanding command
    private var response = [UInt8](repeating: 0, count: 0x2000)
    private var responseLength = -1
    private var packet = [UInt8](repeating: 0, count: 0x2000)
    private var reply = [UInt8](repeating: 0, count: 0x800)

    init(rtkit: RTKit, endpoint: UInt8) {
        afk = AFK(rtkit: rtkit, endpoint: endpoint, verbose: false)
    }

    private func logPrefix() {
        Console.write("  ep "); Console.writeHex(UInt64(afk.endpoint), digits: 2); Console.write(": ")
    }

    /// A mailbox word for this endpoint: ring control, then whatever landed.
    func mailbox(_ m: UInt64) {
        afk.handle(m)
        drain()
    }

    /// Handle every packet the firmware has left in the receive ring.
    func drain() {
        while let e = afk.receive() {
            let n = min(Int(e.size), packet.count)
            if let src = UnsafeRawPointer(bitPattern: UInt(e.payload)) {
                packet.withUnsafeMutableBytes { $0.baseAddress!.copyMemory(from: src, byteCount: n) }
            }
            let channel = e.channel
            afk.advance(past: e)
            if classic {
                packet.withUnsafeBytes { handleClassic(UnsafeRawBufferPointer(rebasing: $0[0..<n]), channel: channel) }
                continue
            }
            packet.withUnsafeBytes { handle(UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
        }
    }

    /// A classic EPIC entry: answer a service call with the echo, ack a
    /// notification (category 1, type 0x10/0x11), ignore the rest.
    private func handleClassic(_ p: UnsafeRawBufferPointer, channel: UInt32) {
        switch EPIC.firstSection(in: p, size: p.count) {
        case .serviceCall(let off, let len, let sseq):
            let call = UnsafeRawBufferPointer(rebasing: p[off..<off + len])
            let index = len >= 12 ? UInt32(littleEndian: call.loadUnaligned(fromByteOffset: 8, as: UInt32.self)) : 0
            let r = reply.withUnsafeMutableBytes {
                EPIC.answerServiceCall(into: $0, seq: classicSeq, subSeq: sseq, call: call, port: echo)
            }
            classicSeq &+= 1
            if tracing {
                logPrefix(); Console.write("classic call "); Console.writeDecimal(UInt64(index))
                Console.write(" on channel "); Console.writeDecimal(UInt64(channel)); Console.writeLine(" -> echo")
            }
            guard let r else { return }
            _ = reply.withUnsafeBytes {
                afk.send(channel: channel, type: EPIC.typeNotifyAck, UnsafeRawBufferPointer(rebasing: $0[0..<r.length]))
            }
        case .notify(let sseq, let type):
            var ack = [UInt8](repeating: 0, count: EPIC.headerSize + EPIC.subHeaderSize + 4)
            let n = ack.withUnsafeMutableBytes { e -> Int in
                [UInt8]().withUnsafeBytes { empty in
                    _ = EPIC.command(into: e, seq: classicSeq, subSeq: sseq, subtype: type, tx: empty, cap: 0)
                    e[EPIC.headerSize + 5] = EPIC.catReply
                    return EPIC.headerSize + EPIC.subHeaderSize + 4
                }
            }
            classicSeq &+= 1
            _ = ack.withUnsafeBytes {
                afk.send(channel: channel, type: EPIC.typeNotifyAck, UnsafeRawBufferPointer(rebasing: $0[0..<n]))
            }
        case .reply, .none:
            break
        }
    }

    private func handle(_ p: UnsafeRawBufferPointer) {
        switch AFKNative.parse(p) {
        case .publish(let ch, let off, let len):
            var name = [UInt8](repeating: 0, count: len)
            for i in 0..<len { name[i] = p[off + i] }
            services.append((ch, name))
            if services.count > 16 { services.removeFirst() }
            if tracing {
                logPrefix(); Console.write("channel "); Console.writeDecimal(UInt64(ch))
                Console.write(" publishes \""); for c in name { Console.putByte(c) }; Console.writeLine("\" -> open")
            }
            sendReport(channel: ch, type: AFKNative.typeOpen)
        case .terminated(let ch):
            for i in 0..<services.count where services[i].channel == ch { services[i].channel = 0 }
            sendReport(channel: ch, type: AFKNative.typeClose)
        case .response(_, let t, let status):
            guard awaited >= 0, t == UInt8(truncatingIfNeeded: awaited) else {
                if tracing { logPrefix(); Console.write("unsolicited response, status "); Console.writeHex(UInt64(status), digits: 8); Console.putByte(0x0a) }
                return
            }
            let n = min(p.count, response.count)
            for i in 0..<n { response[i] = p[i] }
            responseLength = n
            awaited = -1
        case .call(_, let index, _):
            answer(p, index: index)
        case .other(let ch, let type, let kind):
            if tracing {
                logPrefix(); Console.write("channel "); Console.writeDecimal(UInt64(ch))
                Console.write(" type "); Console.writeHex(UInt64(type), digits: 2)
                Console.write(" kind "); Console.writeDecimal(UInt64(kind)); Console.writeLine(" (ignored)")
            }
        case .malformed:
            if tracing { logPrefix(); Console.writeLine("short packet") }
        }
    }

    /// Answer a firmware call: link training on ep 0x2a, the echo elsewhere.
    private func answer(_ call: UnsafeRawBufferPointer, index: UInt32) {
        guard call.count <= reply.count else { return }
        var length = 0
        var action = DPTXAction.none
        reply.withUnsafeMutableBytes { r in
            if let port = dptx, let out = port.serveNative(call: call, reply: r) {
                length = out.length; action = out.action
            } else {
                length = AFKNative.callReply(into: r, call: call)
            }
        }
        // The PHY work happens before the firmware hears back: SetLinkRate's
        // reply is its cue that the lanes are up. The trace comes after the
        // reply: the console is synchronous (a line at 115200 is ~4 ms), and
        // training is a loop of these calls the firmware waits on.
        if let t = typec { t.perform(action) }
        if let p = dptxPhy { p.perform(action) }
        if length > 0 {
            _ = reply.withUnsafeBytes { afk.send(channel: 0, type: 0, UnsafeRawBufferPointer(rebasing: $0[0..<length])) }
        }
        if tracing, dptx != nil {
            logPrefix(); Console.write("call "); Console.writeDecimal(UInt64(index)); Console.write(" ")
            Console.writeLine(DPTXPort.name(of: index))
        }
    }

    private func sendReport(channel: UInt16, type: UInt8) {
        var b = [UInt8](repeating: 0, count: AFKNative.headerSize)
        let n = b.withUnsafeMutableBytes { AFKNative.report(into: $0, channel: channel, type: type) }
        _ = b.withUnsafeBytes { afk.send(channel: 0, type: 0, UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
    }

    // MARK: - AP commands

    /// The newest open channel whose name contains `needle`.
    func channel(named needle: StaticString) -> UInt16? {
        var found: UInt16? = nil
        needle.withUTF8Buffer { n in
            for s in services where s.channel != 0 && s.name.count >= n.count {
                var i = 0
                while i + n.count <= s.name.count {
                    var j = 0
                    while j < n.count && s.name[i + j] == n[j] { j += 1 }
                    if j == n.count { found = s.channel; break }
                    i += 1
                }
            }
        }
        return found
    }

    /// Send a command; the tag to wait for, nil if it did not fit.
    func sendCommand(channel: UInt16, message: UnsafeRawBufferPointer) -> UInt8? {
        tag &+= 1
        if tag == 0 { tag = 1 }
        let n = packet.withUnsafeMutableBytes { AFKNative.command(into: $0, channel: channel, tag: tag, message: message) }
        guard n > 0 else { return nil }
        awaited = Int(tag)
        responseLength = -1
        let sent = packet.withUnsafeBytes { afk.send(channel: 0, type: 0, UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
        if !sent { awaited = -1; return nil }
        return tag
    }

    func hasResponse(tag t: UInt8) -> Bool { responseLength >= 0 && awaited < 0 }

    /// Copy the reply's DCPAVIPC message over `message`; the packet status.
    func takeResponse(into message: UnsafeMutableRawBufferPointer) -> UInt32 {
        let off = AFKNative.messageOffset
        guard responseLength >= off else { return 0xffff_ffff }
        for i in 0..<min(message.count, responseLength - off) { message[i] = response[off + i] }
        let status = response.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 0x1c, as: UInt32.self)) }
        responseLength = -1
        return status
    }

    /// Like `takeResponse`, but also returns how many message bytes were
    /// available (the reply can be far larger than the request — the iBoot
    /// endpoint's GET_TIMING_MODES is the case).
    func takeResponseLen(into message: UnsafeMutableRawBufferPointer) -> (status: UInt32, length: Int) {
        let off = AFKNative.messageOffset
        guard responseLength >= off else { responseLength = -1; return (0xffff_ffff, 0) }
        let n = responseLength - off
        for i in 0..<min(message.count, n) { message[i] = response[off + i] }
        let status = response.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 0x1c, as: UInt32.self)) }
        responseLength = -1
        return (status, n)
    }
}

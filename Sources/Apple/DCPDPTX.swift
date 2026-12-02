// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The dptx-port endpoint driver (ep 0x2a): the live glue that carries the
// DisplayPort/HDMI link bring-up over AFK + EPIC. It brings the endpoint up,
// finds the "dcpdptx-port" service channel the firmware announces, sends the
// AP->DCP service calls (connect to a downstream port, request the display,
// assert hotplug) and — the crux — answers the firmware's link-training
// apcalls while it trains, until the DCP raises HPD.
//
// The wire format underneath is all tested elsewhere: DPTXCommand builds the
// service-call bodies, EPIC frames them into ring entries, DPTXPort answers
// the firmware's calls. This file is the loop that moves entries through the
// ring and cannot be unit-tested — it is verified on the M6 (the FreeBSD
// `m6-test-iomfb.sh plug` step it mirrors).
//
// DPTX service start, port connect, hotplug, and AFK ring-loop handling.

import _Volatile

final class DCPDPTX {
    static let endpoint: UInt8 = 0x2a       // DCP_DPTX_EP

    let afk: AFK
    let port = DPTXPort()
    private(set) var channel: UInt32 = 0
    private(set) var haveChannel = false
    private(set) var connected = false
    var tracing = true

    // One in-flight call at a time, so a few reusable buffers suffice.
    private var txEntry = [UInt8](repeating: 0, count: 0x1000)
    private var ackEntry = [UInt8](repeating: 0, count: 0x1000)
    private var svc = [UInt8](repeating: 0, count: 0x200)
    private var reply = [UInt8](repeating: 0, count: 0x400)
    private var replyLength = 0
    private var seq: UInt16 = 0
    private var subSeq: UInt16 = 0

    init(rtkit: RTKit) {
        afk = AFK(rtkit: rtkit, endpoint: DCPDPTX.endpoint, verbose: false)
    }

    private func log(_ s: StaticString) {
        guard tracing else { return }
        Console.write("  dptx: "); Console.writeLine(s)
    }

    /// Bring the endpoint up and find the dcpdptx-port channel.
    func start(timeoutMilliseconds: UInt64 = 2000) -> Bool {
        // Classic framing: this driver parses EPIC outer + sub-headers.
        guard afk.start(timeoutMilliseconds: timeoutMilliseconds, classic: true) else { log("ep 0x2a did not come up"); return false }
        if findChannel(timeoutMilliseconds: timeoutMilliseconds) {
            haveChannel = true
            if tracing { Console.write("  dptx: channel "); Console.writeDecimal(UInt64(channel)); Console.putByte(0x0a) }
            return true
        }
        log("no dcpdptx-port channel announced")
        return false
    }

    /// The payload bytes of a received entry (after the 16-byte afk_qe).
    private func payload(of e: AFKEntry) -> UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(start: UnsafeRawPointer(bitPattern: UInt(e.payload)), count: Int(e.size))
    }

    /// Service the shared mailbox once (ep 0x2a and 0x37 share one ASC), then
    /// return the next ring entry if the device left one.
    private func nextEntry() -> AFKEntry? {
        switch afk.rtkit.service() {
        case .application(let m, let ep):
            if ep == afk.endpoint { afk.handle(m) }
            // A message for another endpoint (the IOMFB link) is ignored here;
            // the full hdmi_up interleave routes it through DCP instead.
        default:
            break
        }
        return afk.receive()
    }

    /// Scan announced entries for the service name (dcp_afk_find_service): any
    /// entry that carries the name wins its channel.
    private func findChannel(timeoutMilliseconds: UInt64) -> Bool {
        let name: StaticString = "dcpdptx-port"
        let deadline = Timer.now &+ Timer.ticks(milliseconds: timeoutMilliseconds)
        var tries = 0
        while Timer.now < deadline && tries < 64 {
            guard let e = nextEntry() else { continue }
            tries += 1
            let found = contains(payload(of: e), name)
            let ch = e.channel
            afk.advance(past: e)
            if found { channel = ch; return true }
        }
        return false
    }

    private func contains(_ b: UnsafeRawBufferPointer, _ needle: StaticString) -> Bool {
        var hit = false
        needle.withUTF8Buffer { n in
            guard n.count > 0, b.count >= n.count else { return }
            var i = 0
            while i <= b.count - n.count {
                var j = 0
                while j < n.count && b[i + j] == n[j] { j += 1 }
                if j == n.count { hit = true; return }
                i += 1
            }
        }
        return hit
    }

    // MARK: - service calls (AP -> DCP)

    /// Send an EPIC std-service command carrying `svc[0..<len]` and wait for
    /// its reply, answering any firmware apcall that arrives meanwhile. The
    /// reply's service body (past the 0x40 DCPAVIPC header) lands in `reply`;
    /// returns its length or -1.
    private func call(_ len: Int, cap: Int, timeoutMilliseconds: UInt64 = 4000) -> Int {
        let n = txEntry.withUnsafeMutableBytes { e in
            svc.withUnsafeBytes { s in
                EPIC.command(into: e, seq: seq, subSeq: subSeq, subtype: EPIC.subStdService,
                             tx: UnsafeRawBufferPointer(rebasing: s[0..<len]), cap: UInt32(cap))
            }
        }
        seq &+= 1; subSeq &+= 1
        guard n > 0 else { return -1 }
        let sent = txEntry.withUnsafeBytes {
            afk.send(channel: channel, type: EPIC.typeNotify, UnsafeRawBufferPointer(rebasing: $0[0..<n]))
        }
        guard sent else { log("ring full"); return -1 }
        replyLength = -1
        let deadline = Timer.now &+ Timer.ticks(milliseconds: timeoutMilliseconds)
        while Timer.now < deadline {
            guard let e = nextEntry() else { continue }
            let done = process(e, cap: cap)
            afk.advance(past: e)
            if done { return replyLength }
        }
        log("service call timed out")
        return -1
    }

    /// Handle one received entry; true when it was the reply we wait for.
    private func process(_ e: AFKEntry, cap: Int) -> Bool {
        let p = payload(of: e)
        switch EPIC.firstSection(in: p, size: Int(e.size)) {
        case .reply(let retcode, let off, let len):
            let n = min(len, reply.count)
            for i in 0..<n { reply[i] = p[off + i] }
            replyLength = retcode == 0 ? n : -1
            return true
        case .serviceCall(let off, let len, let sseq):
            answer(UnsafeRawBufferPointer(rebasing: p[off..<off + len]), subSeq: sseq)
            return false
        case .notify(let sseq, let type):
            ackNotify(subSeq: sseq, type: type)
            return false
        case .none:
            return false
        }
    }

    /// Process ring entries the device has already left, without touching the
    /// mailbox — for when the DCP's unified receive has already consumed the
    /// mailbox word and just needs the dptx ring drained (the hdmi_up path).
    func drain() {
        while let e = afk.receive() {
            _ = process(e, cap: 0)
            afk.advance(past: e)
        }
    }

    /// Pump the ring without an outstanding call — used while waiting on the
    /// IOMFB side (hotplug) for the firmware's training calls.
    func pump(forMilliseconds ms: UInt64) {
        let deadline = Timer.now &+ Timer.ticks(milliseconds: ms)
        while Timer.now < deadline {
            guard let e = nextEntry() else { continue }
            _ = process(e, cap: 0)
            afk.advance(past: e)
        }
    }

    /// Answer a firmware apcall: DPTXPort fills the reply, EPIC wraps it, and
    /// the PHY work it asks for runs before the ack goes back.
    private func answer(_ call: UnsafeRawBufferPointer, subSeq sseq: UInt16) {
        let r = ackEntry.withUnsafeMutableBytes {
            EPIC.answerServiceCall(into: $0, seq: seq, subSeq: sseq, call: call, port: port)
        }
        seq &+= 1
        guard let r else { return }
        runPHY(r.action)
        _ = ackEntry.withUnsafeBytes {
            afk.send(channel: channel, type: EPIC.typeNotifyAck, UnsafeRawBufferPointer(rebasing: $0[0..<r.length]))
        }
    }

    /// Acknowledge a notification (category 1, type 0x10/0x11): a CAT_REPLY of
    /// the same type and sub seq, empty body (dcp_afk_ack_notify).
    private func ackNotify(subSeq sseq: UInt16, type: UInt16) {
        var ack = [UInt8](repeating: 0, count: EPIC.headerSize + EPIC.subHeaderSize + 4)
        let n = ack.withUnsafeMutableBytes { e -> Int in
            [UInt8]().withUnsafeBytes { empty in
                // Reuse the command builder shape: header + a CAT_REPLY sub.
                _ = EPIC.command(into: e, seq: seq, subSeq: sseq, subtype: type, tx: empty, cap: 0)
                // Patch the category to REPLY (the builder writes NOTIFY).
                e[EPIC.headerSize + 5] = EPIC.catReply
                return EPIC.headerSize + EPIC.subHeaderSize + 4
            }
        }
        seq &+= 1
        _ = ack.withUnsafeBytes {
            afk.send(channel: channel, type: EPIC.typeNotifyAck, UnsafeRawBufferPointer(rebasing: $0[0..<n]))
        }
    }

    /// The PHY work a firmware apcall asked for. The t8152 dptx PHY is not
    /// driven yet, so these are logged and acked — the point this stalls on
    /// the M6 is exactly where that driver is needed next.
    private func runPHY(_ action: DPTXAction) {
        switch action {
        case .setLinkRate(let r):
            if tracing { Console.write("  dptx: PHY set link rate "); Console.writeHex(UInt64(r), digits: 2); Console.putByte(0x0a) }
        case .setLanes(let n):
            if tracing { Console.write("  dptx: PHY set "); Console.writeDecimal(UInt64(n)); Console.writeLine(" lanes") }
        case .activate: log("PHY activate")
        case .deactivate: log("PHY deactivate")
        case .didChangeLinkConfig: Timer.delay(microseconds: 100_000)   // settle
        case .willChangeLinkConfig, .none: break
        }
    }

    // MARK: - the connect / hotplug steps

    /// validateConnection then connectTo then requestDisplay for `target`
    /// (0x8040 by default). Leaves `connected` set on success.
    func connect(target: UInt32 = DPTX.targetDefault) -> Bool {
        guard haveChannel else { return false }
        let ok = svc.withUnsafeMutableBytes { DPTXCommand.validate(into: $0, target: target) } > 0
        _ = ok
        var n = call(0x80, cap: 0x80)
        let validated = n >= 0 && reply.withUnsafeBytes { DPTXCommand.validateConfirmed(UnsafeRawBufferPointer(rebasing: $0[0x40...]), target: target) }
        if !validated { log("validateConnection refused"); return false }

        _ = svc.withUnsafeMutableBytes { DPTXCommand.connect(into: $0, target: target) }
        n = call(0x60, cap: 0x60)
        let confirmed = n >= 0 && reply.withUnsafeBytes { DPTXCommand.connectConfirmed(UnsafeRawBufferPointer(rebasing: $0[0x40...]), target: target) }
        if !confirmed { log("connectTo not confirmed"); return false }

        _ = svc.withUnsafeMutableBytes { DPTXCommand.requestDisplay(into: $0) }
        n = call(0x50, cap: 0x50)
        connected = n >= 0
        if connected { log("connected; display requested") }
        return connected
    }

    /// Assert or clear hotplug. The firmware then trains the link, calling
    /// back through `answer`; pump for a while so those are serviced.
    @discardableResult
    func hotplug(_ hpd: Bool, settleMilliseconds: UInt64 = 1000) -> Bool {
        guard connected else { return false }
        _ = svc.withUnsafeMutableBytes { DPTXCommand.hotplug(into: $0, hpd: hpd) }
        let n = call(0x60, cap: 0x60)
        pump(forMilliseconds: settleMilliseconds)
        return n >= 0
    }
}

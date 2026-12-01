// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// dptx-port: the DisplayPort/HDMI link the DCP trains on endpoint 0x2a. After
// the AP connects a port to a downstream facing port and asks for the display,
// the firmware drives the PHY itself but calls back to the AP for the link
// parameters — max link rate, lane count, drive settings, display hints — and
// only once those are answered does it train and raise HPD (the D575
// hotPlug_notify_gated the pipeline waits on).
//
// DPTX port protocol: apcall responses and AP->DCP service
// calls (apple_dcp_svc_call_afk :2311, connect/hotplug :2789) and the 0x44
// EPIC std-call header (apple_dcp_afk.c :186). This is the pure protocol: the
// reply-byte layout and the command framing, host-tested. The AFK ring that
// carries it, and the PHY programming an answer asks for, are the hardware
// glue on top (DCP.swift).
//
// The 0x44 header is the gotcha that cost the bring-up a day: a firmware call
// is a 0x44-byte `epic_std_call` then the body, and the reply is the same
// header then the reply body. Read or write the body 4 bytes early (a 0x40
// header) and the firmware sees MaxLinkRate/LaneCount/HPD as 0 and never
// trains. `serve` keeps that offset in one tested place.

enum DPTX {
    // apcall indices (enum dptx_apcall).
    static let getMaxDriveSettings: UInt32 = 2
    static let willChangeLinkConfig: UInt32 = 5
    static let didChangeLinkConfig: UInt32 = 6
    static let getMaxLinkRate: UInt32 = 7
    static let getLinkRate: UInt32 = 8
    static let setLinkRate: UInt32 = 9
    static let getMaxLaneCount: UInt32 = 10
    static let getActiveLaneCount: UInt32 = 11
    static let setActiveLaneCount: UInt32 = 12
    static let getSupportsDownSpread: UInt32 = 13
    static let getSupportsLaneMapping: UInt32 = 16
    static let getSupportsHPD: UInt32 = 18
    static let inactiveSinkDetected: UInt32 = 20
    static let setTiledDisplayHints: UInt32 = 21
    // Log-only. A run of DeviceNotResponding, then DeviceNotStarted, then
    // InactiveSinkDetected means AUX never reached the monitor — on a USB-C
    // port, this typically means the dpxbar mux is misconfigured.
    static let deviceNotResponding: UInt32 = 22
    static let deviceNotStarted: UInt32 = 24
    static let activate: UInt32 = 0
    static let deactivate: UInt32 = 1

    static let linkRateHBR3: UInt32 = 0x1e
    static let targetDefault: UInt32 = 0x8040   // die 0, dfp 4 (dptx-phy), core 0, connected
    static let magic: UInt32 = 0x6970_6378      // "xcpi"
    static let epicHeaderSize = 0x44            // epic_std_call
    static let svcHeaderSize = 0x40             // dptx_svc_call (DCPAVIPC)
}

/// What a firmware apcall asks the AP to do on the PHY — the hardware side
/// runs this after the reply bytes are filled, and rewrites the reply to a
/// failure if it cannot (SetLinkRate sets retcode 1 on a PHY timeout).
enum DPTXAction: Equatable {
    case none
    case setLinkRate(UInt32)
    case setLanes(UInt32)
    case activate
    case deactivate
    case willChangeLinkConfig
    case didChangeLinkConfig       // the caller then settles ~100 ms
}

// Little-endian access, bounds-checked (a short reply just leaves the field
// unwritten, as the oracle returns EINVAL rather than overrun).
private func put32(_ b: UnsafeMutableRawBufferPointer, _ o: Int, _ v: UInt32) {
    if o + 4 <= b.count { b.storeBytes(of: v.littleEndian, toByteOffset: o, as: UInt32.self) }
}
private func put64(_ b: UnsafeMutableRawBufferPointer, _ o: Int, _ v: UInt64) {
    if o + 8 <= b.count { b.storeBytes(of: v.littleEndian, toByteOffset: o, as: UInt64.self) }
}
private func load32(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt32 {
    o + 4 <= b.count ? UInt32(littleEndian: b.loadUnaligned(fromByteOffset: o, as: UInt32.self)) : 0
}

/// Answers the firmware's link-training calls and tracks the link state. One
/// per connected port.
final class DPTXPort {
    /// The apcall's name, for the training trace.
    static func name(of index: UInt32) -> StaticString {
        switch index {
        case DPTX.activate: return "Activate"
        case DPTX.deactivate: return "Deactivate"
        case DPTX.getMaxDriveSettings: return "GetMaxDriveSettings"
        case DPTX.willChangeLinkConfig: return "WillChangeLinkConfig"
        case DPTX.didChangeLinkConfig: return "DidChangeLinkConfig"
        case DPTX.getMaxLinkRate: return "GetMaxLinkRate"
        case DPTX.getLinkRate: return "GetLinkRate"
        case DPTX.setLinkRate: return "SetLinkRate"
        case DPTX.getMaxLaneCount: return "GetMaxLaneCount"
        case DPTX.getActiveLaneCount: return "GetActiveLaneCount"
        case DPTX.setActiveLaneCount: return "SetActiveLaneCount"
        case DPTX.getSupportsDownSpread: return "GetSupportsDownspread"
        case DPTX.getSupportsLaneMapping: return "GetSupportsLaneMapping"
        case DPTX.getSupportsHPD: return "GetSupportsHPD"
        case DPTX.inactiveSinkDetected: return "InactiveSinkDetected"
        case DPTX.setTiledDisplayHints: return "SetDisplayHints"
        case DPTX.deviceNotResponding: return "DeviceNotResponding"
        case DPTX.deviceNotStarted: return "DeviceNotStarted"
        default: return "?"
        }
    }

    var linkRate: UInt32 = 0
    var lanes: UInt32 = 0
    var maxRate: UInt32 = DPTX.linkRateHBR3
    var maxLanes: UInt64 = 4
    var supportsHPD = true
    /// Answer every call with the plain echo (retcode 0), none of the
    /// link-training answers: FreeBSD's apple_dcp_generic_call, for an
    /// endpoint whose call indices mean something else (dcpav, ep 0x24).
    var echoOnly = false
    private(set) var calls = 0

    // Reply-body offsets (m1n1 dptx_reply_*): retcode @0, the value @0x10.
    private static let retcode = 0
    private static let value = 0x10
    private static let drivePreemph = 0x18
    private static let downspreadValue = 0x20
    private static let hintsAllocation = 0x70   // 0x18 bytes, zeroed
    private static let hintsRetcode = 0x90

    /// Answer apcall `index`. `body` is the request (past the 0x44 header),
    /// `reply` the reply body (zeroed, past its own header). Returns the PHY
    /// work the caller must do. The default is echo + retcode 0, already done
    /// by `serve`; here only the per-call fields are set.
    func answer(index: UInt32, body: UnsafeRawBufferPointer, reply: UnsafeMutableRawBufferPointer) -> DPTXAction {
        calls += 1
        if echoOnly { return .none }
        switch index {
        case DPTX.getMaxLinkRate:
            put32(reply, Self.value, maxRate)
        case DPTX.getLinkRate:
            put32(reply, Self.value, linkRate)
        case DPTX.setLinkRate:
            let v = load32(body, Self.value)
            linkRate = v
            put32(reply, Self.value, v)
            return .setLinkRate(v)
        case DPTX.getMaxLaneCount:
            put64(reply, Self.value, maxLanes)
        case DPTX.getActiveLaneCount:
            put64(reply, Self.value, UInt64(lanes))
        case DPTX.setActiveLaneCount:
            let v = load32(body, Self.value)
            if v > 2 && v != 4 {                 // only 1, 2 or 4 lanes
                put32(reply, Self.retcode, 1)
                put64(reply, Self.value, 0)
                return .none
            }
            lanes = v
            put64(reply, Self.value, UInt64(v))
            return .setLanes(v)
        case DPTX.getSupportsHPD:
            put32(reply, Self.value, supportsHPD ? 1 : 0)
        case DPTX.getSupportsDownSpread:
            // A different layout: ret at +0x10, value at +0x20, both 0.
            put32(reply, Self.value, 0)
            put32(reply, Self.downspreadValue, 0)
        case DPTX.getSupportsLaneMapping:
            put32(reply, Self.value, 0)
        case DPTX.getMaxDriveSettings:
            put64(reply, Self.value, 3)          // max_swing
            put32(reply, Self.drivePreemph, 3)   // max_preemph
        case DPTX.setTiledDisplayHints:
            // Re-echo the request over the retcode zero: SetDisplayHints keeps
            // the request's first word (the "valid" byte macOS logs), its
            // retcode is at +0x90. Then zero the 0x18-byte IOAVDisplayAllocation
            // at +0x70. The firmware's buffer is >= 0x94; guard exactly as the
            // oracle (rlen >= 0x88 / >= 0x94) so a short reply never inverts a
            // range.
            let n = min(body.count, reply.count)
            for i in 0..<n { reply[i] = body[i] }
            if reply.count >= Self.hintsAllocation + 0x18 {
                for i in Self.hintsAllocation..<(Self.hintsAllocation + 0x18) { reply[i] = 0 }
            }
            if reply.count >= Self.hintsRetcode + 4 { put32(reply, Self.hintsRetcode, 0) }
        case DPTX.activate:
            return .activate
        case DPTX.deactivate:
            return .deactivate
        case DPTX.willChangeLinkConfig:
            return .willChangeLinkConfig
        case DPTX.didChangeLinkConfig:
            return .didChangeLinkConfig
        default:
            break                                // InactiveSinkDetected, and the rest: ack
        }
        return .none
    }

    /// Serve one inbound firmware call. `payload` is the whole entry body — a
    /// 0x44 `epic_std_call` header then the request. `reply` must be at least
    /// `0x44 + len`; it gets the header back (status word zeroed, never the
    /// firmware's uninitialised one) and the answered body. Returns the reply
    /// length and the PHY action. nil length means the payload was malformed.
    func serve(payload: UnsafeRawBufferPointer, reply: UnsafeMutableRawBufferPointer) -> (length: Int, action: DPTXAction)? {
        let h = DPTX.epicHeaderSize
        guard payload.count >= h else { return nil }
        let type = load32(payload, 8)
        let len = Int(load32(payload, 0xc))
        guard payload.count >= h + len, reply.count >= h + len else { return nil }
        // Copy the call header into the reply, then zero the status word: it
        // is uninitialised heap in the request and must not be echoed back.
        for i in 0..<h { reply[i] = payload[i] }
        put32(reply, 0, 0)
        // Echo the body (the default), then let the answer override fields.
        for i in 0..<len { reply[h + i] = payload[h + i] }
        put32(UnsafeMutableRawBufferPointer(rebasing: reply[h..<h + len]), DPTXPort.retcode, 0)
        let action = answer(index: type,
                            body: UnsafeRawBufferPointer(rebasing: payload[h..<h + len]),
                            reply: UnsafeMutableRawBufferPointer(rebasing: reply[h..<h + len]))
        return (h + len, action)
    }

    /// Serve one firmware call in AFK native framing (AFKNative): `call` is
    /// the whole packet, the body at +0x60. The reply is the packet back as
    /// kind 2 with status 0 and the body echoed, its first word (the
    /// retcode) zeroed, then answered — the same body `serve` hands
    /// `answer`, without the 0x44 EPIC header. nil for a packet that is not a
    /// call.
    func serveNative(call: UnsafeRawBufferPointer, reply: UnsafeMutableRawBufferPointer) -> (length: Int, action: DPTXAction)? {
        guard case .call(_, let index, let blen) = AFKNative.parse(call) else { return nil }
        let n = AFKNative.callReply(into: reply, call: call)
        guard n > 0 else { return nil }
        let b = AFKNative.callBodyOffset
        let body = UnsafeMutableRawBufferPointer(rebasing: reply[b..<b + blen])
        put32(body, DPTXPort.retcode, 0)
        let action = answer(index: index,
                            body: UnsafeRawBufferPointer(rebasing: call[b..<b + blen]),
                            reply: body)
        return (n, action)
    }
}

/// Builds the AP->DCP service calls (connect, hotplug, …): a 0x40 DCPAVIPC
/// header then the body, the whole message padded to the larger of the
/// request and the expected reply. Pure framing; the AFK EPIC transport sends
/// it. The reply comes back in the same shape — body at +0x40.
enum DPTXCommand {
    /// Write the 0x40 header. `declaredLen` is the body length the firmware is
    /// told (request body + its pad, as the oracle sets data_len).
    static func header(into b: UnsafeMutableRawBufferPointer, group: UInt16, command: UInt32, declaredLen: Int) {
        for i in 0..<min(DPTX.svcHeaderSize, b.count) { b[i] = 0 }
        if b.count >= 4 { b.storeBytes(of: group.littleEndian, toByteOffset: 2, as: UInt16.self) }
        put32(b, 4, command)
        put32(b, 8, UInt32(declaredLen))
        put32(b, 0xc, DPTX.magic)
    }

    private static func total(dataLen: Int, dataPad: Int, outLen: Int, outPad: Int) -> Int {
        DPTX.svcHeaderSize + max(dataLen + dataPad, outLen + outPad)
    }

    /// validateConnection: group 0, command 12, body {u32 0x100, u32 target}.
    /// Returns the message length (>= this must fit in `b`).
    static func validate(into b: UnsafeMutableRawBufferPointer, target: UInt32) -> Int {
        let n = total(dataLen: 8, dataPad: 40, outLen: 40, outPad: 0)
        header(into: b, group: 0, command: 12, declaredLen: 8 + 40)
        put32(b, DPTX.svcHeaderSize + 0, 0x100)
        put32(b, DPTX.svcHeaderSize + 4, target)
        return n
    }

    /// connectTo: group 0, command 11, body {u32 (supportsHPD ? 0x100 : 0),
    /// u32 target}.
    static func connect(into b: UnsafeMutableRawBufferPointer, target: UInt32, supportsHPD: Bool = true) -> Int {
        let n = total(dataLen: 8, dataPad: 24, outLen: 8, outPad: 24)
        header(into: b, group: 0, command: 11, declaredLen: 8 + 24)
        put32(b, DPTX.svcHeaderSize + 0, supportsHPD ? 0x100 : 0)
        put32(b, DPTX.svcHeaderSize + 4, target)
        return n
    }

    /// requestDisplay: group 0, command 6, no body.
    static func requestDisplay(into b: UnsafeMutableRawBufferPointer) -> Int {
        let n = total(dataLen: 0, dataPad: 16, outLen: 0, outPad: 16)
        header(into: b, group: 0, command: 6, declaredLen: 16)
        return n
    }

    /// hotplug: group 8, command 8, body dptx_hotplug_cmd {pad[16], u32 hpd}.
    static func hotplug(into b: UnsafeMutableRawBufferPointer, hpd: Bool) -> Int {
        let n = total(dataLen: 0x14, dataPad: 12, outLen: 0x14, outPad: 12)
        header(into: b, group: 8, command: 8, declaredLen: 0x14 + 12)
        put32(b, DPTX.svcHeaderSize + 0x10, hpd ? 1 : 0)
        return n
    }

    /// ReadDPCD on ep 0x27 `dcpdp-device` (index 6, DCPAVIPC flags 1): body
    /// +0 address, +0x10 count, +0x20 AUX timeout (ms); the reply has its
    /// retcode at body +0x30 and the bytes at body +0x40. The message is
    /// exactly 0x40 + its declared body (0x40 + n), as native framing wants.
    static func readDPCD(into b: UnsafeMutableRawBufferPointer, address: UInt32, count: Int) -> Int {
        let body = 0x40 + count
        let n = DPTX.svcHeaderSize + body
        guard count > 0, count <= 16, b.count >= n else { return 0 }
        for i in 0..<n { b[i] = 0 }
        header(into: b, group: 1, command: 6, declaredLen: body)
        put32(b, DPTX.svcHeaderSize + 0x00, address)
        put32(b, DPTX.svcHeaderSize + 0x10, UInt32(count))
        put32(b, DPTX.svcHeaderSize + 0x20, 500)
        return n
    }
    static func dpcdRetcode(_ reply: UnsafeRawBufferPointer) -> UInt32 { load32(reply, DPTX.svcHeaderSize + 0x30) }
    static let dpcdDataOffset = DPTX.svcHeaderSize + 0x40

    /// validateConnection is confirmed when the reply body's first word is
    /// 0x100 and the second is the target (apple_dcp.c:2810-2817).
    static func validateConfirmed(_ reply: UnsafeRawBufferPointer, target: UInt32) -> Bool {
        load32(reply, 0) == 0x100 && load32(reply, 4) == target
    }
    /// connectTo is confirmed when the reply body's target word matches.
    static func connectConfirmed(_ reply: UnsafeRawBufferPointer, target: UInt32) -> Bool {
        load32(reply, 4) == target
    }
}

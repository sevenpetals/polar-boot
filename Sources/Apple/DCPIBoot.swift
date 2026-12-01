// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Lighting a display through the DCP's *iBoot* protocol (endpoint 0x23),
// where the firmware drives the ATC PHY and trains the link itself — the AP
// sends no PHY writes at all. This is how iBoot lights the early boot screen
// on a USB-C DP monitor, and iBoot carries no ATC-PHY code (confirmed in the
// j873g iBoot: no SetLinkRate/initDPTX/initACIO). The full macOS protocol
// (IOMFB ep 0x37 + dptx-port ep 0x2a) instead delegates the PHY to the AP —
// the path in DCPDP.swift that trains but never locks. This is the opposite
// bet: let the firmware do the PHY.
//
// Ported from m1n1 (MIT, @4184923) src/dcp_iboot.c, fw/dcp/iboot.py and
// proxyclient/experiments/dcpext_iboot.py, which light a dcpext/USB-C port
// this way. The transport is the native AFK + EPIC std-service (0xc0) call we
// already run for ep 0x2a (DCPNative); only the message body differs — a
// 16-byte {op, len, 0, 0} header instead of the DCPAVIPC "xcpi" header.

import _Volatile

enum IBoot {
    static let endpoint: UInt8 = 0x23
    static let setSurface: UInt32 = 1
    static let setPower: UInt32 = 2
    static let getHPD: UInt32 = 3
    static let getTimingModes: UInt32 = 4
    static let getColorModes: UInt32 = 5
    static let setMode: UInt32 = 6
    static let swapBegin: UInt32 = 15
    static let swapSetLayer: UInt32 = 16
    static let swapEnd: UInt32 = 18

    // dcp_timing_mode_t / dcp_color_mode_t are 24 bytes each.
    static let modeSize = 24
}

extension DCP {
    /// The whole iBoot-protocol path for `typec.port`: power the DISPEXT
    /// domains, take the DCPEXT over, start ep 0x23 (and 0x27 for DPCD), poll
    /// GET_HPD until the firmware trains the link, pick a mode, set it, and
    /// read DPCD 0x205 to confirm. No ATC-PHY programming on our side.
    static func lightDPIBoot(_ typec: TypeCDP, existing: DCP? = nil) -> DCP? {
        let port = typec.port
        Console.write("dp-iboot: receptacle "); Console.writeDecimal(UInt64(port.receptacle))
        Console.write(" (atc"); Console.writeDecimal(UInt64(port.atc)); Console.write(" -> dcpext")
        Console.writeDecimal(UInt64(port.dcpext)); Console.writeLine(")")

        // The PD controller still has to enter DP alt mode and raise HPD, and
        // the DISPEXT sub-domains still have to be on (the firmware asserts
        // otherwise). The firmware does the ATC PHY, so no phyDPMode here.
        guard typec.waitForDisplay() != nil else { return existing }
        guard typec.powerUp() else { return existing }

        let dcp: DCP
        if let e = existing { dcp = e } else {
            guard let d = takeOver(path: port.dcpPath, disp: port.dispPath,
                                   bandwidth: port.bandwidthRequest) else { return nil }
            dcp = d
        }
        guard dcp.findDispDART() else { Console.writeLine("dp-iboot: no display DART"); return dcp }
        _ = dcp.lightViaIBoot(typec)
        return dcp
    }

    /// Start ep 0x23, find the disp0 service, drive it to a lit link.
    func lightViaIBoot(_ typec: TypeCDP?) -> Bool {
        // ep 0x20 (system) and 0x27 (DPCD read) alongside the iBoot endpoint,
        // as the m1n1 dcpext experiment starts them.
        _ = startEndpoint(0x20)
        guard let ib = startEndpoint(IBoot.endpoint) else { Console.writeLine("dp-iboot: ep 0x23 did not start"); return false }
        _ = startEndpoint(0x27)

        guard let ch = ibChannel(ib) else {
            Console.writeLine("dp-iboot: no disp0 service published (names above)"); return false
        }
        if tracing { Console.write("dp-iboot: disp0 service channel "); Console.writeDecimal(UInt64(ch)); Console.putByte(0x0a) }

        // Trigger the firmware to power up and train: the dptx-port connect /
        // requestDisplay / hotplug, but with NO AP-side PHY programming
        // (drivePHY: false) — the firmware drives the ATC PHY in this path.
        if let t = typec {
            guard plugDP(t, rateCap: TypeCDPLayout.rateHBR2, drivePHY: false) else {
                Console.writeLine("dp-iboot: dptx-port trigger failed"); return false
            }
        }

        // GET_HPD: the firmware raises HPD once it has trained the link. Poll
        // up to 20 s (alt mode enters ~1 s here; training follows).
        var timingCount = 0, colorCount = 0
        let deadline = Timer.now &+ Timer.ticks(milliseconds: 20_000)
        var hpd = false
        while Timer.now < deadline {
            guard let r = ibCmd(ib, ch, IBoot.getHPD, replyCap: 16) else { return false }
            if r.count >= 12 {
                hpd = r.bytes[0] != 0
                timingCount = Int(le32(r.bytes, 4)); colorCount = Int(le32(r.bytes, 8))
            }
            if hpd { break }
            Timer.delay(microseconds: 200_000)
        }
        guard hpd else { Console.writeLine("dp-iboot: no HPD (firmware did not train the link)"); return false }
        Console.write("dp-iboot: HPD up, "); Console.writeDecimal(UInt64(timingCount))
        Console.write(" timing modes, "); Console.writeDecimal(UInt64(colorCount)); Console.writeLine(" colour modes")

        // Pick the first valid timing within our cap, and the first valid
        // colour (prefer <= 32 bpp), as the m1n1 experiment sorts.
        guard let t = ibGetModes(ib, ch, IBoot.getTimingModes),
              let c = ibGetModes(ib, ch, IBoot.getColorModes) else { return false }
        guard let tm = pickTiming(t.bytes, count: t.count / IBoot.modeSize) else {
            Console.writeLine("dp-iboot: no usable timing mode"); return false
        }
        guard let cm = pickColor(c.bytes, count: c.count / IBoot.modeSize) else {
            Console.writeLine("dp-iboot: no usable colour mode"); return false
        }
        let w = Int(le32(tm, 4)), h = Int(le32(tm, 8))
        Console.write("dp-iboot: mode "); Console.writeDecimal(UInt64(w)); Console.write("x"); Console.writeDecimal(UInt64(h))
        Console.putByte(0x0a)

        // setPower(1), then set_mode {timing, colour}.
        var one: [UInt8] = [1]
        _ = ibCmd(ib, ch, IBoot.setPower, body: &one, replyCap: 16)
        var modeBody = [UInt8](repeating: 0, count: 2 * IBoot.modeSize)
        for i in 0..<IBoot.modeSize { modeBody[i] = tm[i]; modeBody[IBoot.modeSize + i] = cm[i] }
        guard ibCmd(ib, ch, IBoot.setMode, body: &modeBody, replyCap: 16) != nil else {
            Console.writeLine("dp-iboot: set_mode failed"); return false
        }

        // Put our surface up (own_alloc + the iBoot swap), so there is a
        // picture and the link stays up.
        if ownPhysical == 0 { _ = allocateOwnSurface(width: w, height: h) }
        ownWidth = w; ownHeight = h
        paintSurface()
        _ = ibSwap(ib, ch, width: w, height: h)

        return reportDPCD()
    }

    // MARK: - the iBoot service channel and command transport

    /// The disp0 service channel: "disp0-service" on the internal DCP,
    /// "dispext0:…disp0…" on a DCPEXT. Match loosely and, failing that, the
    /// published names are logged for the next try.
    private func ibChannel(_ e: DCPNativeEndpoint) -> UInt16? {
        if !pump(until: { e.channel(named: "disp0-service") != nil || e.channel(named: "disp0") != nil },
                 milliseconds: 3000) {}
        return e.channel(named: "disp0-service") ?? e.channel(named: "disp0")
    }

    /// Build a txcmd {op, 16+len, 0, 0} + body, send it, return the reply
    /// payload (past the 8-byte rxcmd header). `replyCap` sizes the reply
    /// buffer; the firmware's reply can be much larger than the request.
    @discardableResult
    func ibCmd(_ e: DCPNativeEndpoint, _ channel: UInt16, _ op: UInt32,
               body: inout [UInt8], replyCap: Int) -> (bytes: [UInt8], count: Int)? {
        var req = [UInt8](repeating: 0, count: 16 + body.count)
        putLE32(&req, 0, op)
        putLE32(&req, 4, UInt32(16 + body.count))
        for i in 0..<body.count { req[16 + i] = body[i] }
        // reply buffer = 8-byte rxcmd header + room for the payload.
        var reply = [UInt8](repeating: 0, count: 8 + max(replyCap, 16))
        guard let (status, n) = ibSendRecv(e, channel, req, &reply) else {
            Console.write("dp-iboot: op "); Console.writeDecimal(UInt64(op)); Console.writeLine(" timed out"); return nil
        }
        if status != 0 {
            Console.write("dp-iboot: op "); Console.writeDecimal(UInt64(op))
            Console.write(" status "); Console.writeHex(UInt64(status), digits: 8); Console.putByte(0x0a)
            return nil
        }
        // rxcmd: op at +0, len at +4, payload at +8. The real reply (n) can
        // exceed our buffer; never index past it.
        let avail = min(n, reply.count)
        guard avail >= 8 else { return ([], 0) }
        let rlen = min(Int(le32(reply, 4)), avail)
        let payloadLen = rlen >= 8 ? rlen - 8 : 0
        var out = [UInt8](repeating: 0, count: payloadLen)
        for i in 0..<payloadLen { out[i] = reply[8 + i] }
        return (out, payloadLen)
    }

    /// Convenience for the no-body commands.
    func ibCmd(_ e: DCPNativeEndpoint, _ channel: UInt16, _ op: UInt32, replyCap: Int) -> (bytes: [UInt8], count: Int)? {
        var empty: [UInt8] = []
        return ibCmd(e, channel, op, body: &empty, replyCap: replyCap)
    }

    private func ibGetModes(_ e: DCPNativeEndpoint, _ channel: UInt16, _ op: UInt32) -> (bytes: [UInt8], count: Int)? {
        // reply: {u32 count, modes[]}. Return the modes bytes and their length.
        guard let r = ibCmd(e, channel, op, replyCap: 0x1800) else { return nil }
        guard r.count >= 4 else { return ([], 0) }
        let modes = r.count - 4
        var out = [UInt8](repeating: 0, count: modes)
        for i in 0..<modes { out[i] = r.bytes[4 + i] }
        return (out, modes)
    }

    /// Send a tight request and receive into a separate (larger) reply buffer.
    private func ibSendRecv(_ e: DCPNativeEndpoint, _ channel: UInt16, _ request: [UInt8],
                            _ reply: inout [UInt8], timeoutMilliseconds: UInt64 = 8000) -> (UInt32, Int)? {
        guard let tag = request.withUnsafeBytes({ e.sendCommand(channel: channel, message: $0) }) else {
            Console.writeLine("dp-iboot: command did not fit the ring"); return nil
        }
        guard pump(until: { e.hasResponse(tag: tag) }, milliseconds: timeoutMilliseconds) else { return nil }
        return reply.withUnsafeMutableBytes { e.takeResponseLen(into: $0) }
    }

    // MARK: - mode choice

    private func pickTiming(_ b: [UInt8], count: Int) -> [UInt8]? {
        var best: [UInt8]? = nil
        var bestArea = 0
        for i in 0..<count {
            let o = i * IBoot.modeSize
            guard o + IBoot.modeSize <= b.count else { break }
            if le32(b, o) == 0 { continue }                       // valid
            let w = Int(le32(b, o + 4)), h = Int(le32(b, o + 8))
            if w == 0 || h == 0 || w > Int(DCP.dpMaxWidth) || h > Int(DCP.dpMaxHeight) { continue }
            if w * h > bestArea { bestArea = w * h; best = Array(b[o..<o + IBoot.modeSize]) }
        }
        return best
    }

    private func pickColor(_ b: [UInt8], count: Int) -> [UInt8]? {
        var best: [UInt8]? = nil
        var bestBpp = 0
        for i in 0..<count {
            let o = i * IBoot.modeSize
            guard o + IBoot.modeSize <= b.count else { break }
            if le32(b, o) == 0 { continue }
            let bpp = Int(le32(b, o + 16))
            if bpp > 32 { continue }
            if bpp > bestBpp { bestBpp = bpp; best = Array(b[o..<o + IBoot.modeSize]) }
        }
        return best ?? (count > 0 ? Array(b[0..<IBoot.modeSize]) : nil)
    }

    // MARK: - swap (present our surface)

    /// swap_begin -> swap_set_layer(our surface) -> swap_end. The layer struct
    /// is t8152 (os firmware >= 13.3): {u32 unk, u32 layer_id, dcp_layer_t
    /// layer, u32 unk3, u32 unk4, rect src, rect dst, u32 unk2}.
    private func ibSwap(_ e: DCPNativeEndpoint, _ ch: UInt16, width w: Int, height h: Int) -> Bool {
        guard let r = ibCmd(e, ch, IBoot.swapBegin, replyCap: 128) else { return false }
        // swap_start_resp: {u32 unk1, unk2, unk3, swap_id, unk4}
        let swapID = r.count >= 16 ? le32(r.bytes, 12) : 0

        // dcp_layer_t is 176 bytes: planes[3] (48 each = 144), then unk,
        // plane_cnt, width, height, surface_fmt, colorspace, eotf, transform.
        var layer = [UInt8](repeating: 0, count: 176)
        // plane 0: {u32 unk1, u64 addr@+8, u32 tile_size@+16, u32 stride@+20,
        //           u32 unk2[4]@+24, u32 addr_format@+40, u32 unk3@+44}
        putLE64(&layer, 8, ownDeviceAddress)
        putLE32(&layer, 20, UInt32(w * 4))                        // stride
        putLE32(&layer, 40, 1)                                    // addr_format = PLANAR
        putLE32(&layer, 144 + 4, 1)                               // plane_cnt
        putLE32(&layer, 144 + 8, UInt32(w))                       // width
        putLE32(&layer, 144 + 12, UInt32(h))                      // height
        putLE32(&layer, 144 + 16, 1)                              // surface_fmt = BGRA
        putLE32(&layer, 144 + 20, 2)                              // colorspace
        putLE32(&layer, 144 + 24, 1)                              // eotf = GAMMA_SDR
        layer[144 + 28] = 0                                       // transform = NONE

        // v13_3 set_layer: unk(4) layer_id(4) layer(176) unk3(4) unk4(4) src(16) dst(16) unk2(4) = 228
        var cmd = [UInt8](repeating: 0, count: 228)
        putLE32(&cmd, 4, 0)                                       // layer_id 0
        for i in 0..<176 { cmd[8 + i] = layer[i] }
        // src rect at +8+176+8 = +192, dst at +208: {w,h,x,y}
        putLE32(&cmd, 192, UInt32(w)); putLE32(&cmd, 196, UInt32(h))
        putLE32(&cmd, 208, UInt32(w)); putLE32(&cmd, 212, UInt32(h))
        guard ibCmd(e, ch, IBoot.swapSetLayer, body: &cmd, replyCap: 128) != nil else {
            Console.writeLine("dp-iboot: swap_set_layer failed"); return false
        }
        var end = [UInt8](repeating: 0, count: 12)
        _ = ibCmd(e, ch, IBoot.swapEnd, body: &end, replyCap: 128)
        if tracing { Console.write("dp-iboot: swap id "); Console.writeHex(UInt64(swapID), digits: 8); Console.putByte(0x0a) }
        return true
    }

    // MARK: - little-endian helpers

    private func le32(_ b: [UInt8], _ o: Int) -> UInt32 {
        guard o + 4 <= b.count else { return 0 }
        return UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }
    private func putLE32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) {
        if o + 4 <= b.count { for i in 0..<4 { b[o + i] = UInt8(truncatingIfNeeded: v >> (8 * i)) } }
    }
    private func putLE64(_ b: inout [UInt8], _ o: Int, _ v: UInt64) {
        if o + 8 <= b.count { for i in 0..<8 { b[o + i] = UInt8(truncatingIfNeeded: v >> (8 * i)) } }
    }
}

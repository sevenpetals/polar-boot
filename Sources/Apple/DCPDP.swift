// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Lighting a USB-C DisplayPort monitor on the M6 before any OS runs: one
// rear receptacle, its DCPEXT, all the way to a swapped-in surface and the
// sink's own word that the stream is up. The pieces are tested elsewhere
// (TypeCDPLayout, AFKNative, DPTXPort, IOMFBSwap, DCPAVMode); this is the
// order they must happen in, which only the machine can check.
//
//   PD: SSPS S0, wait DP + HPD          (TypeCDP.waitForDisplay)
//   power: DISPEXT sub-domains, PSD, ATC USB   (TypeCDP.powerUp)
//   PHY: initACIO(3) + initAUX           (TypeCDP.phyDPMode)
//   DCPEXT takeover -> IOMFB start_signal + setPowerState
//   ep 0x24, ep 0x2a (training calls -> TypeCDP.perform), ep 0x25-0x29
//   validateConnection, connectTo, requestDisplay; 1 s; hotplug(1)
//   D575 hotPlug_notify_gated -> mode -> setPowerState(1) + set_digital_out_mode
//   D576 -> swap -> DPCD 0x202..0x205: 0x205 bit 0 is "lit", not training
//
// High-level HDMI and USB-C DisplayPort bring-up orchestration (
// apple_dcp_hdmi_light :5556, apple_dcp_dpcd :2937), BSD-2-Clause; the
// sequence lit both rear ports on 2026-10-09.

extension DCP {
    /// The surface is allocated once, at the largest mode we will drive, so
    /// a later mode change never needs a second one (FreeBSD :4667).
    static let dpMaxWidth: UInt32 = 3840
    static let dpMaxHeight: UInt32 = 2160

    /// The largest mode a link-rate cap can carry over 4 lanes at 8 bpc.
    /// 3840x2160@60 needs ~12.5 Gb/s: HBR2 x4 (17.3) carries it, HBR x4 (8.6)
    /// does not — picking 4K over an HBR link made the post-mode retrain fail
    /// on port 4 (2026-10-09). Below HBR2, stay at or under 1920x1200.
    static func modeCap(forRate rate: UInt32) -> (UInt32, UInt32) {
        rate >= TypeCDPLayout.rateHBR2 ? (dpMaxWidth, dpMaxHeight) : (1920, 1200)
    }

    /// The mode cap `showDP` picks under; set from the port's rate cap.
    nonisolated(unsafe) static var modeCap: (UInt32, UInt32) = (dpMaxWidth, dpMaxHeight)

    /// Everything from PD to a picture on `typec.port`. `existing` is this
    /// DCPEXT if an earlier command already took it over (one takeover per
    /// boot). Returns the DCP, lit or not, so the caller keeps it.
    static func lightDP(_ typec: TypeCDP, rateCap: UInt32, existing: DCP? = nil, quiet: Bool = false) -> DCP? {
        let port = typec.port
        Console.write("dp: receptacle "); Console.writeDecimal(UInt64(port.receptacle))
        Console.write(" (atc"); Console.writeDecimal(UInt64(port.atc)); Console.write(" -> dcpext")
        Console.writeDecimal(UInt64(port.dcpext)); Console.writeLine(")")
        guard let data = typec.waitForDisplay() else { return existing }
        guard typec.powerUp() else { return existing }

        // FreeBSD's order: its DCP driver takes the DCPEXT over and starts
        // the IOMFB pipeline at attach, long before the PHY goes into DP
        // mode. With the PHY first, training never locked here.
        let dcp: DCP
        if let e = existing { dcp = e } else {
            guard let d = takeOver(path: port.dcpPath, disp: port.dispPath,
                                   bandwidth: port.bandwidthRequest) else { return nil }
            dcp = d
        }
        if quiet { dcp.tracing = false; typec.tracing = false }
        guard dcp.startPipeline() else { return dcp }
        guard dcp.findDispDART() else { Console.writeLine("dp: no display DART"); return dcp }

        guard typec.phyDPMode(flipped: data.flipped) else { return dcp }
        guard typec.powerDPStream() else { return dcp }
        DCP.modeCap = DCP.modeCap(forRate: rateCap)
        guard dcp.plugDP(typec, rateCap: rateCap) else { return dcp }
        _ = dcp.showDP()
        return dcp
    }

    /// The dptx endpoints and the plug: ep 0x24, ep 0x2a with the training
    /// answers wired to the PHY, ep 0x25-0x29, then validate / connect /
    /// requestDisplay / hotplug on dcpdptx-port 0 (the dpphy).
    func plugDP(_ typec: TypeCDP, rateCap: UInt32, drivePHY: Bool = true) -> Bool {
        return plugDP(target: typec.port.target, typec: typec, rateCap: rateCap, drivePHY: drivePHY)
    }

    /// The native dptx-port connect, generalised: an explicit `target`
    /// (0x8010/0x8030 for the DCPEXT USB-C ports, 0x8040 for the internal
    /// dptx-phy = HDMI) and an optional TypeCDP (nil = no AP PHY writes, the
    /// firmware drives the PHY — the internal dptx-phy is firmware-driven).
    func plugDP(target: UInt32, typec: TypeCDP?, rateCap: UInt32, drivePHY: Bool, dptxPhy: DPTXPhy? = nil) -> Bool {
        // ep 0x24 first: DCPEXT1's firmware asserts here if the DISPEXT1
        // sub-domains are off — powerUp has already turned them on.
        // FreeBSD opened it in classic framing and never called it.
        if startEndpoint(0x24, classic: true) == nil { Console.writeLine("dp: ep 0x24 did not start; going on") }
        let port = DPTXPort()
        port.maxRate = rateCap
        // `drivePHY` false: answer the firmware's apcalls but install no TypeCDP,
        // so we make no ATC-PHY writes — the firmware drives the PHY.
        guard let dp = startEndpoint(0x2a, dptx: port, typec: drivePHY ? typec : nil, dptxPhy: dptxPhy) else { return false }
        for ep: UInt8 in 0x25...0x29 where startEndpoint(ep) == nil {
            Console.write("dp: ep "); Console.writeHex(UInt64(ep), digits: 2); Console.writeLine(" did not start; going on")
        }
        guard pump(until: { dp.channel(named: "dcpdptx-port-epic:0") != nil }, milliseconds: 2000),
              let ch = dp.channel(named: "dcpdptx-port-epic:0") else {
            Console.writeLine("dp: no dcpdptx-port-epic:0 published"); return false
        }
        dpChannel = ch

        var m = [UInt8](repeating: 0, count: 0x100)
        var n = m.withUnsafeMutableBytes { DPTXCommand.validate(into: $0, target: target) }
        guard sendDP(dp, ch, &m, n, "validateConnection"),
              m.withUnsafeBytes({ DPTXCommand.validateConfirmed(UnsafeRawBufferPointer(rebasing: $0[0x40...]), target: target) }) else {
            Console.write("dp: target "); Console.writeHex(UInt64(target), digits: 4); Console.writeLine(" not valid for this port")
            return false
        }
        n = m.withUnsafeMutableBytes { DPTXCommand.connect(into: $0, target: target) }
        guard sendDP(dp, ch, &m, n, "connectTo"),
              m.withUnsafeBytes({ DPTXCommand.connectConfirmed(UnsafeRawBufferPointer(rebasing: $0[0x40...]), target: target) }) else {
            Console.writeLine("dp: connectTo not confirmed"); return false
        }
        n = m.withUnsafeMutableBytes { DPTXCommand.requestDisplay(into: $0) }
        guard sendDP(dp, ch, &m, n, "requestDisplay") else { return false }
        _ = pump(until: { false }, milliseconds: 1000)
        n = m.withUnsafeMutableBytes { DPTXCommand.hotplug(into: $0, hpd: true) }
        guard sendDP(dp, ch, &m, n, "hotplug") else { return false }
        Console.writeLine("dp: connected, hotplug sent; the firmware trains now")
        return true
    }

    /// Replug in the same DCPEXT session (FreeBSD apple_dcp_tbt_unplug /
    /// the m6-displayd replug): hotplug(0), the dpxbar down, the PHY back to
    /// reset and up again in `flipped`'s orientation (`clearCtrl`: also clear
    /// TX_DP_CTRL0 bits 0/7/10, an experiment), Activate by hand (the
    /// firmware does not call it again), hotplug(1), then the IOMFB half.
    func replugDP(_ typec: TypeCDP, flipped: Bool, clearCtrl: Bool) -> Bool {
        guard let dp = endpoint(0x2a), dpChannel != 0 else { Console.writeLine("dp: run `dcp dp` first"); return false }
        var m = [UInt8](repeating: 0, count: 0x100)
        var n = m.withUnsafeMutableBytes { DPTXCommand.hotplug(into: $0, hpd: false) }
        _ = sendDP(dp, dpChannel, &m, n, "hotplug(0)")
        _ = pump(until: { false }, milliseconds: 1000)
        typec.perform(.willChangeLinkConfig)
        typec.phyDown()
        guard typec.phyDPMode(flipped: flipped) else { return false }
        typec.clearCtrlBits = clearCtrl
        typec.perform(.activate)
        plugged = false
        n = m.withUnsafeMutableBytes { DPTXCommand.hotplug(into: $0, hpd: true) }
        guard sendDP(dp, dpChannel, &m, n, "hotplug(1)") else { return false }
        return showDP()
    }

    /// Send `m[0..<n]` (exactly the declared length) and take the reply back
    /// into `m`. False on a timeout or a non-zero packet status.
    private func sendDP(_ e: DCPNativeEndpoint, _ ch: UInt16, _ m: inout [UInt8], _ n: Int,
                        _ what: StaticString) -> Bool {
        var msg = Array(m[0..<n])
        guard let status = command(e, channel: ch, &msg) else {
            Console.write("dp: "); Console.write(what); Console.writeLine(" timed out"); return false
        }
        for i in 0..<n { m[i] = msg[i] }
        if status != 0 {
            Console.write("dp: "); Console.write(what); Console.write(" status "); Console.writeHex(UInt64(status), digits: 8)
            Console.putByte(0x0a)
            return false
        }
        if tracing { Console.write("dp: "); Console.write(what); Console.writeLine(" ok") }
        return true
    }

    /// The IOMFB half once the link trains: wait for the plug, pick a mode,
    /// power the pipe, swap our surface in, then ask the sink.
    func showDP() -> Bool {
        let gotPlug = pump(until: { self.plugged }, milliseconds: 20_000)
        if !gotPlug { Console.writeLine("dp: no hotPlug_notify_gated (training failed or no sink)"); return false }
        _ = pump(until: { false }, milliseconds: 1000)      // let the DCPAV dicts land

        var color: UInt32 = 3, timing: UInt32 = 89, w = 1280, h = 720
        if let m = avp.pick(maxWidth: DCP.modeCap.0, maxHeight: DCP.modeCap.1) {
            color = m.color; timing = m.timing; w = Int(m.width); h = Int(m.height)
        } else {
            Console.writeLine("dp: no mode in the DCPAV dicts; trying timing 89 colour 3 (1280x720)")
        }
        Console.write("dp: mode "); Console.writeDecimal(UInt64(w)); Console.write("x"); Console.writeDecimal(UInt64(h))
        Console.write(" (timing "); Console.writeDecimal(UInt64(timing)); Console.write(", colour ")
        Console.writeDecimal(UInt64(color)); Console.writeLine(")")

        if ownPhysical == 0 {
            guard allocateOwnSurface(width: Int(DCP.dpMaxWidth), height: Int(DCP.dpMaxHeight)) else {
                Console.writeLine("dp: no memory for the surface"); return false
            }
        }
        ownWidth = w; ownHeight = h
        paintSurface()

        var power = [UInt8](repeating: 0, count: 16); power[0] = 1
        _ = power.withUnsafeBytes { call("setPowerState", input: $0) }
        var mode = [UInt8](repeating: 0, count: 8)
        mode.withUnsafeMutableBytes { put32($0, 0, color); put32($0, 4, timing) }
        guard mode.withUnsafeBytes({ call("set_digital_out_mode", input: $0) }) == .ok else {
            Console.writeLine("dp: set_digital_out_mode failed"); return false
        }
        if !pump(until: { self.poweredOn }, milliseconds: 20_000) {
            Console.writeLine("dp: no powerstate_notify; swapping anyway")
        }
        let before = swapsCompleted
        guard swap(width: w, height: h) else { return false }
        let swapped = pump(until: { self.swapsCompleted != before }, milliseconds: 5_000)
        Console.writeLine(swapped ? "dp: swap complete" : "dp: swap completion not seen")
        let lit = reportDPCD()
        if lit { attachConsole(width: w, height: h) }
        return lit
    }

    /// DPCD 0x202..0x205 through the firmware (ep 0x27 dcpdp-device). The
    /// verdict is 0x205 bit 0 (SINK_STATUS: receive port 0 in sync); the
    /// M6's lit monitors read 77 77 01 01.
    @discardableResult
    func reportDPCD() -> Bool {
        // The sink syncs to the stream a little after swap_complete: the first
        // read straight after the swap gave 77 77 01 00 on the M6, a re-read
        // 77 77 01 01. Poll up to 2 s for 0x205 bit 0.
        var b = [UInt8](repeating: 0, count: 4)
        var tries = 0
        repeat {
            guard readDPCD(0x202, into: &b) else { Console.writeLine("dp: DPCD read failed"); return false }
            if b[3] & 1 != 0 || (b[0] == 0xff && b[1] == 0xff) { break }
            _ = pump(until: { false }, milliseconds: 200)
            tries += 1
        } while tries < 10
        Console.write("dp: DPCD 0x202:")
        for v in b { Console.write(" "); Console.writeHex(UInt64(v), digits: 2, prefix: false) }
        // All-ones lane status is not a sink talking: it is a read that did
        // not reach one (seen on the M6 right after a failed training).
        if b[0] == 0xff && b[1] == 0xff { Console.writeLine("  -> not a real read; no verdict"); return false }
        let lit = b[3] & 1 != 0
        Console.writeLine(lit ? "  -> 0x205 bit0=1, lit" : "  -> 0x205 bit0=0, NOT lit")
        return lit
    }

    /// ReadDPCD (index 6) on ep 0x27 `dcpdp-device`, up to 16 bytes.
    func readDPCD(_ address: UInt32, into out: inout [UInt8]) -> Bool {
        guard let e = endpoint(0x27), let ch = e.channel(named: "dcpdp-device"), out.count > 0, out.count <= 16 else {
            return false
        }
        var m = [UInt8](repeating: 0, count: 0x80 + out.count)
        let n = m.withUnsafeMutableBytes { DPTXCommand.readDPCD(into: $0, address: address, count: out.count) }
        var msg = Array(m[0..<n])
        guard let status = command(e, channel: ch, &msg), status == 0 else { return false }
        guard msg.withUnsafeBytes({ DPTXCommand.dpcdRetcode($0) }) == 0 else { return false }
        for i in 0..<out.count { out[i] = msg[DPTXCommand.dpcdDataOffset + i] }
        return true
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// Pins the dptx-port protocol: apcall answers and AP->DCP service-call framing
/// (apple_dcp_svc_call_afk :2311, connect/hotplug :2789). The 0x44 EPIC
/// header is the gotcha that cost the bring-up a day, so `serve` is tested
/// end to end — a reply landing 4 bytes early is the whole bug.
final class DPTXPortTests: XCTestCase {
    private func read32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }
    private func read64(_ b: [UInt8], _ o: Int) -> UInt64 {
        UInt64(read32(b, o)) | UInt64(read32(b, o + 4)) << 32
    }
    private func read16(_ b: [UInt8], _ o: Int) -> UInt16 { UInt16(b[o]) | UInt16(b[o + 1]) << 8 }

    /// An inbound firmware call: 0x44 epic_std_call header (type @8, len @0xc)
    /// then `body`.
    private func makeCall(type: UInt32, body: [UInt8]) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 0x44 + body.count)
        for i in 0..<4 { p[8 + i] = UInt8(truncatingIfNeeded: type >> (i * 8)) }
        for i in 0..<4 { p[0xc + i] = UInt8(truncatingIfNeeded: UInt32(body.count) >> (i * 8)) }
        for i in 0..<4 { p[0x10 + i] = UInt8(truncatingIfNeeded: UInt32(0x6970_6378) >> (i * 8)) }
        for (i, v) in body.enumerated() { p[0x44 + i] = v }
        return p
    }

    private func serve(_ port: DPTXPort, type: UInt32, bodyLen: Int = 0x40,
                       body: [UInt8]? = nil) -> (reply: [UInt8], action: DPTXAction) {
        let b = body ?? [UInt8](repeating: 0, count: bodyLen)
        let payload = makeCall(type: type, body: b)
        var reply = [UInt8](repeating: 0xee, count: 0x44 + b.count)
        var action: DPTXAction = .none
        payload.withUnsafeBytes { p in
            reply.withUnsafeMutableBytes { r in
                guard let out = port.serve(payload: p, reply: r) else { return XCTFail("serve nil") }
                XCTAssertEqual(out.length, 0x44 + b.count)
                action = out.action
            }
        }
        return (reply, action)
    }

    /// The reply value for GetMaxLinkRate lands at body+0x10 = payload+0x54,
    /// which is exactly what the 0x44 (not 0x40) header gets right.
    func testGetMaxLinkRateAtRightOffset() {
        let port = DPTXPort()
        let (reply, action) = serve(port, type: DPTX.getMaxLinkRate)
        XCTAssertEqual(action, .none)
        XCTAssertEqual(read32(reply, 0x44 + 0x10), 0x1e)   // HBR3, at body+0x10
        XCTAssertEqual(read32(reply, 0), 0)                // status word zeroed
        XCTAssertEqual(read32(reply, 0x44 + 0), 0)         // retcode 0
        // Nothing written at the wrong (0x40-header) offset body+0xc.
        XCTAssertEqual(read32(reply, 0x44 + 0xc), 0)
    }

    func testLaneCountAndLinkRate() {
        let port = DPTXPort()
        XCTAssertEqual(read64(serve(port, type: DPTX.getMaxLaneCount).reply, 0x44 + 0x10), 4)

        // SetLinkRate 0x1e: echoed at +0x10, state updated, PHY action raised.
        var body = [UInt8](repeating: 0, count: 0x40); body[0x10] = 0x1e
        let (r, a) = serve(port, type: DPTX.setLinkRate, body: body)
        XCTAssertEqual(a, .setLinkRate(0x1e))
        XCTAssertEqual(read32(r, 0x44 + 0x10), 0x1e)
        XCTAssertEqual(port.linkRate, 0x1e)
        XCTAssertEqual(read32(serve(port, type: DPTX.getLinkRate).reply, 0x44 + 0x10), 0x1e)

        // SetActiveLaneCount 4 accepted; 3 refused with retcode 1.
        var four = [UInt8](repeating: 0, count: 0x40); four[0x10] = 4
        let (r4, a4) = serve(port, type: DPTX.setActiveLaneCount, body: four)
        XCTAssertEqual(a4, .setLanes(4))
        XCTAssertEqual(read64(r4, 0x44 + 0x10), 4)
        XCTAssertEqual(read32(r4, 0x44 + 0), 0)
        XCTAssertEqual(port.lanes, 4)

        var three = [UInt8](repeating: 0, count: 0x40); three[0x10] = 3
        let (r3, a3) = serve(port, type: DPTX.setActiveLaneCount, body: three)
        XCTAssertEqual(a3, .none)
        XCTAssertEqual(read32(r3, 0x44 + 0), 1)            // retcode 1, refused
        XCTAssertEqual(read64(r3, 0x44 + 0x10), 0)
        XCTAssertEqual(port.lanes, 4)                      // unchanged
    }

    func testHPDAndDownspreadAndDrive() {
        let port = DPTXPort()
        XCTAssertEqual(read32(serve(port, type: DPTX.getSupportsHPD).reply, 0x44 + 0x10), 1)
        // GetSupportsDownspread: ret @0x10 and value @0x20, both 0 (special).
        let ds = serve(port, type: DPTX.getSupportsDownSpread).reply
        XCTAssertEqual(read32(ds, 0x44 + 0x10), 0)
        XCTAssertEqual(read32(ds, 0x44 + 0x20), 0)
        // GetMaxDriveSettings: swing 3 @0x10, preemph 3 @0x18.
        let dr = serve(port, type: DPTX.getMaxDriveSettings).reply
        XCTAssertEqual(read64(dr, 0x44 + 0x10), 3)
        XCTAssertEqual(read32(dr, 0x44 + 0x18), 3)
        XCTAssertEqual(read32(serve(port, type: DPTX.getSupportsLaneMapping).reply, 0x44 + 0x10), 0)
    }

    /// SetDisplayHints: echo the request, zero the 0x18-byte allocation at
    /// +0x70, retcode at +0x90 (valid byte at request+0 is read by macOS).
    func testSetDisplayHints() {
        let port = DPTXPort()
        // The firmware's SetDisplayHints buffer is >= 0x94: 0x6c of hints
        // then room for the IOAVDisplayAllocation reply at +0x70 and the
        // retcode at +0x90.
        var body = [UInt8](repeating: 0xa5, count: 0x94)
        body[0] = 1
        let (reply, action) = serve(port, type: DPTX.setTiledDisplayHints, bodyLen: 0x94, body: body)
        _ = action
        XCTAssertEqual(reply[0x44 + 0], 1)                 // echoed valid byte
        for i in 0..<0x18 { XCTAssertEqual(reply[0x44 + 0x70 + i], 0) }  // allocation zeroed
        XCTAssertEqual(read32(reply, 0x44 + 0x90), 0)      // retcode
    }

    func testControlCallsRaiseActions() {
        let port = DPTXPort()
        XCTAssertEqual(serve(port, type: DPTX.activate).action, .activate)
        XCTAssertEqual(serve(port, type: DPTX.deactivate).action, .deactivate)
        XCTAssertEqual(serve(port, type: DPTX.willChangeLinkConfig).action, .willChangeLinkConfig)
        XCTAssertEqual(serve(port, type: DPTX.didChangeLinkConfig).action, .didChangeLinkConfig)
        XCTAssertEqual(serve(port, type: DPTX.inactiveSinkDetected).action, .none)
    }

    func testServeRejectsShortPayload() {
        let port = DPTXPort()
        var tiny = [UInt8](repeating: 0, count: 0x20)
        var reply = [UInt8](repeating: 0, count: 0x80)
        tiny.withUnsafeBytes { p in
            reply.withUnsafeMutableBytes { r in
                XCTAssertNil(port.serve(payload: p, reply: r))
            }
        }
    }

    // MARK: - AP -> DCP service calls

    func testValidateCommand() {
        var b = [UInt8](repeating: 0xcc, count: 0x80)
        let n = b.withUnsafeMutableBytes { DPTXCommand.validate(into: $0, target: 0x8040) }
        XCTAssertEqual(n, 0x40 + 48)                       // header + max(8+40, 40)
        XCTAssertEqual(read16(b, 2), 0)                    // group 0
        XCTAssertEqual(read32(b, 4), 12)                   // command
        XCTAssertEqual(read32(b, 8), 48)                   // declared len = 8 + 40 pad
        XCTAssertEqual(read32(b, 0xc), 0x6970_6378)        // magic
        XCTAssertEqual(read32(b, 0x40 + 0), 0x100)
        XCTAssertEqual(read32(b, 0x40 + 4), 0x8040)
    }

    func testConnectHotplugRequestCommands() {
        var b = [UInt8](repeating: 0, count: 0x80)
        let cn = b.withUnsafeMutableBytes { DPTXCommand.connect(into: $0, target: 0x8040) }
        XCTAssertEqual(cn, 0x40 + 32)
        XCTAssertEqual(read32(b, 4), 11)
        XCTAssertEqual(read32(b, 0x40 + 0), 0x100)         // supportsHPD
        XCTAssertEqual(read32(b, 0x40 + 4), 0x8040)

        var h = [UInt8](repeating: 0, count: 0x80)
        let hn = h.withUnsafeMutableBytes { DPTXCommand.hotplug(into: $0, hpd: true) }
        XCTAssertEqual(hn, 0x40 + 32)
        XCTAssertEqual(read16(h, 2), 8)                    // group 8
        XCTAssertEqual(read32(h, 4), 8)                    // command 8
        XCTAssertEqual(read32(h, 0x40 + 0x10), 1)          // hpd at body+0x10

        var rq = [UInt8](repeating: 0, count: 0x80)
        let rn = rq.withUnsafeMutableBytes { DPTXCommand.requestDisplay(into: $0) }
        XCTAssertEqual(rn, 0x40 + 16)
        XCTAssertEqual(read32(rq, 4), 6)                   // command 6
        XCTAssertEqual(read32(rq, 8), 16)                  // declared len = pad only
    }

    func testReplyConfirmations() {
        var vr = [UInt8](repeating: 0, count: 0x40)
        vr[0] = 0x00; vr[1] = 0x01            // 0x100
        vr[4] = 0x40; vr[5] = 0x80            // 0x8040
        vr.withUnsafeBytes {
            XCTAssertTrue(DPTXCommand.validateConfirmed($0, target: 0x8040))
            XCTAssertTrue(DPTXCommand.connectConfirmed($0, target: 0x8040))
            XCTAssertFalse(DPTXCommand.validateConfirmed($0, target: 0x8041))
        }
    }
}

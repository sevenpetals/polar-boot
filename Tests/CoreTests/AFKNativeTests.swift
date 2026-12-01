// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// Pins AFK native framing (report/entry/command layout) used by DCPEXT0/1
/// spoke when the M6's USB-C DP ports lit on 2026-10-09.
final class AFKNativeTests: XCTestCase {
    private func r32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }
    private func w32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) {
        for i in 0..<4 { b[o + i] = UInt8(truncatingIfNeeded: v >> (8 * i)) }
    }
    private func parse(_ b: [UInt8]) -> AFKNative.Packet { b.withUnsafeBytes { AFKNative.parse($0) } }

    func testPublishAndTerminated() {
        var p = [UInt8](repeating: 0, count: 0x18 + 0x20)
        p[2] = 5; p[0x10] = 0x11; p[0x11] = 0
        let name = Array("dcpdptx-port-epic:0".utf8)
        for (i, c) in name.enumerated() { p[0x18 + i] = c }
        XCTAssertEqual(parse(p), .publish(channel: 5, nameOffset: 0x18, nameLength: name.count))
        p[0x10] = 0x14
        XCTAssertEqual(parse(p), .terminated(channel: 5))
        XCTAssertEqual(parse([UInt8](repeating: 0, count: 0x10)), .malformed)
    }

    /// Open is a 0x18-byte report: channel, len 0x10, type 0x12, kind 0, internal 1.
    func testOpenReport() {
        var b = [UInt8](repeating: 0xee, count: 0x40)
        let n = b.withUnsafeMutableBytes { AFKNative.report(into: $0, channel: 7, type: AFKNative.typeOpen) }
        XCTAssertEqual(n, 0x18)
        XCTAssertEqual(b[2], 7); XCTAssertEqual(r32(b, 4), 0x10)
        XCTAssertEqual(b[0x10], 0x12); XCTAssertEqual(b[0x11], 0); XCTAssertEqual(b[0x12], 1)
        XCTAssertEqual(b[0x13], 0)
    }

    /// A command carries the DCPAVIPC message at +0x20; len = 0x18 + message.
    func testCommandPacketAndResponse() {
        var msg = [UInt8](repeating: 0, count: 0x40 + 0x30)
        let ml = msg.withUnsafeMutableBytes { DPTXCommand.validate(into: $0, target: 0x8010) }
        XCTAssertEqual(ml, 0x70)        // exactly 0x40 + declared body (0x30): native demands it
        var b = [UInt8](repeating: 0, count: 0x100)
        let n = b.withUnsafeMutableBytes { out in
            msg.withUnsafeBytes { AFKNative.command(into: out, channel: 3, tag: 9, message: UnsafeRawBufferPointer(rebasing: $0[0..<ml])) }
        }
        XCTAssertEqual(n, 0x20 + 0x70)
        XCTAssertEqual(b[0], 9); XCTAssertEqual(b[2], 3); XCTAssertEqual(r32(b, 4), 0x18 + 0x70)
        XCTAssertEqual(b[0x10], 0xc0); XCTAssertEqual(b[0x11], 1); XCTAssertEqual(b[0x19], 9)
        XCTAssertEqual(r32(b, 0x1c), 0x70)
        XCTAssertEqual(r32(b, 0x20 + 0xc), DPTX.magic)
        XCTAssertEqual(r32(b, 0x20 + 0x44), 0x8010)
        // The firmware's reply: kind 2, same tag, status 0.
        b[0x11] = 2
        w32(&b, 0x1c, 0)
        XCTAssertEqual(parse(Array(b[0..<n])), .response(channel: 3, tag: 9, status: 0))
    }

    /// A firmware GetMaxLinkRate in native framing: body at +0x60, our value
    /// at body+0x10, the reply is the packet back as kind 2 with +0x1c = 0.
    func testServeNativeGetMaxLinkRate() {
        var call = [UInt8](repeating: 0, count: 0x60 + 0x40)
        call[2] = 4; call[0x10] = 0xc0; call[0x11] = 1; call[0x19] = 0x33
        w32(&call, 0x1c, 0x80)                          // reply capacity, must come back 0
        w32(&call, 0x24, DPTX.getMaxLinkRate)
        w32(&call, 0x28, 0x40)
        w32(&call, 0x60, 0xdead_beef)                   // request's first word: retcode slot
        let port = DPTXPort()
        port.maxRate = TypeCDPLayout.rateHBR            // an HBR-only sink's cap
        var reply = [UInt8](repeating: 0xee, count: call.count)
        var got: (Int, DPTXAction)? = nil
        call.withUnsafeBytes { c in
            reply.withUnsafeMutableBytes { r in got = port.serveNative(call: c, reply: r).map { ($0.length, $0.action) } }
        }
        XCTAssertEqual(got?.0, call.count)
        XCTAssertEqual(got?.1, DPTXAction.none)
        XCTAssertEqual(reply[0x11], 2); XCTAssertEqual(reply[0x12], 0); XCTAssertEqual(reply[0x19], 0x33)
        XCTAssertEqual(r32(reply, 0x1c), 0)
        XCTAssertEqual(r32(reply, 0x60), 0)             // retcode
        XCTAssertEqual(r32(reply, 0x60 + 0x10), 0x0a)
    }

    /// ReadDPCD (ep 0x27 dcpdp-device, index 6): DCPAVIPC flags 1, body
    /// addr / n / timeout, declared 0x40 + n so the message is exactly
    /// 0x80 + n (apple_dcp_dpcd :2937).
    func testReadDPCDMessage() {
        var b = [UInt8](repeating: 0xee, count: 0x100)
        let n = b.withUnsafeMutableBytes { DPTXCommand.readDPCD(into: $0, address: 0x202, count: 4) }
        XCTAssertEqual(n, 0x84)
        XCTAssertEqual(b[2], 1); XCTAssertEqual(r32(b, 4), 6); XCTAssertEqual(r32(b, 8), 0x44)
        XCTAssertEqual(r32(b, 0xc), DPTX.magic)
        XCTAssertEqual(r32(b, 0x40), 0x202); XCTAssertEqual(r32(b, 0x50), 4); XCTAssertEqual(r32(b, 0x60), 500)
        XCTAssertEqual(r32(b, 0x70), 0)                 // retcode slot zeroed
        XCTAssertEqual(DPTXCommand.dpcdDataOffset, 0x80)
        XCTAssertEqual(b.withUnsafeMutableBytes { DPTXCommand.readDPCD(into: $0, address: 0, count: 17) }, 0)
    }

    func testServeNativeSetLinkRateRaisesAction() {
        var call = [UInt8](repeating: 0, count: 0x60 + 0x20)
        call[0x11] = 1
        w32(&call, 0x24, DPTX.setLinkRate)
        w32(&call, 0x28, 0x20)
        w32(&call, 0x60 + 0x10, 0x14)
        let port = DPTXPort()
        var reply = [UInt8](repeating: 0, count: call.count)
        var action: DPTXAction? = nil
        call.withUnsafeBytes { c in reply.withUnsafeMutableBytes { action = port.serveNative(call: c, reply: $0)?.action } }
        XCTAssertEqual(action, .setLinkRate(0x14))
        XCTAssertEqual(r32(reply, 0x60 + 0x10), 0x14)  // echoed
        // A report is not a call.
        var report = [UInt8](repeating: 0, count: 0x40)
        report[0x10] = 0x11
        report.withUnsafeBytes { c in reply.withUnsafeMutableBytes { XCTAssertNil(port.serveNative(call: c, reply: $0)) } }
    }
}

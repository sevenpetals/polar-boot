// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// The DWC3 device-mode encodings, pinned against the values m1n1's gadget
/// (`src/usb_dwc3.c`) programs — the gadget known to enumerate on these
/// machines. The driver trusts these; the machine cannot be asked on the host.
final class DWC3LayoutTests: XCTestCase {
    func testRegisterOffsets() {
        XCTAssertEqual(DWC3.gevntadrlo, 0xc400)
        XCTAssertEqual(DWC3.gevntcount, 0xc40c)
        XCTAssertEqual(DWC3.dcfg, 0xc700)
        XCTAssertEqual(DWC3.dctl, 0xc704)
        XCTAssertEqual(DWC3.dsts, 0xc70c)
        XCTAssertEqual(DWC3.dgcmd, 0xc714)
        XCTAssertEqual(DWC3.dalepena, 0xc720)
        XCTAssertEqual(DWC3.depcmdpar2(0), 0xc800)
        XCTAssertEqual(DWC3.depcmdpar0(5), 0xc858)
        XCTAssertEqual(DWC3.depcmd(5), 0xc85c)
    }

    /// m1n1's DEPCFG table, endpoint by endpoint.
    func testEndpointConfigMatchesM1n1() {
        func cfg(_ ep: Int, _ t: DWC3.EndpointType, _ mps: UInt32) -> [UInt32] {
            let (a, b) = DWC3.endpointConfig(ep: ep, type: t, maxPacket: mps)
            return [a, b]
        }
        XCTAssertEqual(cfg(0, .control, 64), [0x0000_0200, 0x0000_0500])
        XCTAssertEqual(cfg(1, .control, 64), [0x0000_0200, 0x0200_0500])
        XCTAssertEqual(cfg(3, .interrupt, 64), [0x0006_0206, 0x0600_0500])
        XCTAssertEqual(cfg(5, .bulk, 512), [0x000a_1004, 0x0a00_0500])
        XCTAssertEqual(cfg(4, .bulk, 512), [0x0008_1004, 0x0800_0500])
    }

    func testPhysicalEndpointNumbers() {
        XCTAssertEqual(DWC3.physical(address: 0x00), 0)
        XCTAssertEqual(DWC3.physical(address: 0x80), 1)
        XCTAssertEqual(DWC3.physical(address: 0x81), 3)
        XCTAssertEqual(DWC3.physical(address: 0x02), 4)
        XCTAssertEqual(DWC3.physical(address: 0x82), 5)
    }

    func testTRBEncoding() {
        let normal = DWC3.TRB(buffer: 0x1_4001_4000, length: 0x4000, kind: .normal)
        XCTAssertEqual(normal.bufferLow, 0x4001_4000)
        XCTAssertEqual(normal.bufferHigh, 1)
        XCTAssertEqual(normal.size, 0x4000)
        XCTAssertEqual(normal.control, 0x413)                    // HWO LST ISP_IMI, NORMAL
        XCTAssertEqual(DWC3.TRB(buffer: 0, length: 8, kind: .controlSetup).control, 0x423)
        XCTAssertEqual(DWC3.TRB(buffer: 0, length: 0, kind: .controlStatus2).control, 0x433)
        XCTAssertEqual(DWC3.TRB(buffer: 0, length: 0, kind: .controlStatus3).control, 0x443)
        XCTAssertEqual(DWC3.TRB(buffer: 0, length: 0, kind: .controlData).control, 0x453)
        // Remaining length ignores TRB status in the top byte.
        let done = DWC3.TRB(bufferLow: 0, bufferHigh: 0, size: 0x4000_0123, control: 0)
        XCTAssertEqual(done.remaining, 0x123)
    }

    func testEventDecoding() {
        XCTAssertEqual(DWC3.decode(0x101), .device(.reset))
        XCTAssertEqual(DWC3.decode(0x201), .device(.connectDone))
        XCTAssertEqual(DWC3.decode(0x001), .device(.disconnect))
        XCTAssertEqual(DWC3.decode(0x48), .endpoint(ep: 4, kind: .transferComplete, status: 0))
        let notReady = DWC3.decode(0x20c2)
        XCTAssertEqual(notReady, .endpoint(ep: 1, kind: .transferNotReady, status: 2))
        if case .endpoint(_, _, let status) = notReady {
            XCTAssertTrue(DWC3.notReadyIsStatus(status))
        }
        XCTAssertFalse(DWC3.notReadyIsStatus(1))
    }

    func testSetupPacket() {
        let bytes: [UInt8] = [0x80, 0x06, 0x00, 0x02, 0x00, 0x00, 0xff, 0x00]
        let s = bytes.withUnsafeBytes { USBSetup($0.baseAddress!) }
        XCTAssertTrue(s.deviceToHost)
        XCTAssertEqual(s.type, 0)
        XCTAssertEqual(s.recipient, 0)
        XCTAssertEqual(s.request, 6)
        XCTAssertEqual(s.descriptorType, 2)
        XCTAssertEqual(s.descriptorIndex, 0)
        XCTAssertEqual(s.length, 255)
        let lineState: [UInt8] = [0x21, 0x22, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00]
        let c = lineState.withUnsafeBytes { USBSetup($0.baseAddress!) }
        XCTAssertEqual(c.type, 1)
        XCTAssertEqual(c.recipient, 1)
        XCTAssertEqual(c.value, 3)
    }
}

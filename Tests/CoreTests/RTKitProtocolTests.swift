// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class RTKitProtocolTests: XCTestCase {
    func testMessageType() {
        // The type lives in bits 59:52.
        let m = RTKitProtocol.message(type: 8, 0x1234)
        XCTAssertEqual(m, 0x0080_0000_0000_1234)
        XCTAssertEqual(RTKitProtocol.type(of: m), 8)
        XCTAssertEqual(RTKitProtocol.type(of: 0x00b0_0000_0000_0020), 0xb)
    }

    func testHello() {
        let hello = RTKitProtocol.message(type: RTKitProtocol.hello, 0x000c_000b)   // min 11, max 12
        let v = RTKitProtocol.helloVersions(hello)
        XCTAssertEqual(v.min, 11)
        XCTAssertEqual(v.max, 12)
        XCTAssertEqual(RTKitProtocol.agreedVersion(min: v.min, max: v.max), 12)
        // Cap at what we support, and reject ranges that do not overlap.
        XCTAssertEqual(RTKitProtocol.agreedVersion(min: 11, max: 11), 11)
        XCTAssertEqual(RTKitProtocol.agreedVersion(min: 11, max: 99), 12)
        XCTAssertNil(RTKitProtocol.agreedVersion(min: 13, max: 14))
        XCTAssertNil(RTKitProtocol.agreedVersion(min: 1, max: 10))

        let ack = RTKitProtocol.helloAck(version: 12)
        XCTAssertEqual(RTKitProtocol.type(of: ack), RTKitProtocol.helloAck)
        XCTAssertEqual(RTKitProtocol.helloVersions(ack).min, 12)
        XCTAssertEqual(RTKitProtocol.helloVersions(ack).max, 12)
    }

    func testPowerState() {
        let m = RTKitProtocol.setIOPPower(.initializing)
        XCTAssertEqual(RTKitProtocol.type(of: m), RTKitProtocol.iopPowerState)
        XCTAssertEqual(RTKitProtocol.powerState(m), 0x220)
        XCTAssertEqual(RTKitProtocol.powerState(RTKitProtocol.setAPPower(.on)), 0x20)
        XCTAssertEqual(RTKitProtocol.type(of: RTKitProtocol.setAPPower(.on)), 0xb)
    }

    func testEndpointMap() {
        // base 1, bits 0 and 5 set, last chunk
        let m = RTKitProtocol.message(type: RTKitProtocol.endpointMap, 0x0008_0001_0000_0021)
        XCTAssertEqual(RTKitProtocol.epmapBitmap(m), 0x21)
        XCTAssertEqual(RTKitProtocol.epmapBase(m), 1)
        XCTAssertTrue(RTKitProtocol.epmapIsLast(m))

        let more = RTKitProtocol.epmapReply(base: 1, last: false)
        XCTAssertEqual(RTKitProtocol.type(of: more), RTKitProtocol.endpointMap)
        XCTAssertEqual(RTKitProtocol.epmapBase(more), 1)
        XCTAssertEqual(more & 1, 1)                       // MORE
        XCTAssertEqual(more & RTKitProtocol.epmapDone, 0)

        let last = RTKitProtocol.epmapReply(base: 0, last: true)
        XCTAssertEqual(last & RTKitProtocol.epmapDone, RTKitProtocol.epmapDone)
        XCTAssertEqual(last & 1, 0)
    }

    func testStartEndpoint() {
        let m = RTKitProtocol.startEndpoint(0x20)
        XCTAssertEqual(RTKitProtocol.type(of: m), RTKitProtocol.startEndpoint)
        XCTAssertEqual((m >> 32) & 0xff, 0x20)
        XCTAssertEqual(m & 0x2, 0x2)                      // the start flag
    }

    func testBufferRequest() {
        // 4 pages at an address the device owns
        let request = RTKitProtocol.message(type: RTKitProtocol.bufferRequest,
                                            (4 << 44) | 0x8_0123_4000)
        XCTAssertEqual(RTKitProtocol.bufferRequestPages(request), 4)
        XCTAssertEqual(RTKitProtocol.bufferRequestAddress(request), 0x8_0123_4000)

        let reply = RTKitProtocol.bufferReply(pages: 4, address: 0x1_0000)
        XCTAssertEqual(RTKitProtocol.type(of: reply), RTKitProtocol.bufferRequest)
        XCTAssertEqual(RTKitProtocol.bufferRequestPages(reply), 4)
        XCTAssertEqual(RTKitProtocol.bufferRequestAddress(reply), 0x1_0000)
    }
}

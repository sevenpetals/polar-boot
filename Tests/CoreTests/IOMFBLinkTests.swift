// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// A scripted DCP on the far side of endpoint 0x37: it reads and writes the
/// same shared block the link does, and answers the way the M6's firmware
/// does during IOMFB bring-up on Apple t8152.
final class FakeDCP: IOMFBPort {
    let shm: UnsafeMutableRawPointer
    var inbox: [UInt64] = []            // DCP -> AP, oldest first
    var sent: [UInt64] = []             // AP -> DCP, everything
    var sayInit = true
    var sayReady = true
    var answerCalls = true
    var events: [IOMFBEvent] = []

    /// Calls the AP made, by tag, with their input bytes.
    var received: [(tag: UInt32, input: [UInt8], top: Bool)] = []
    /// What the DCP answers per tag (written into `out`).
    var replies: [UInt32: [UInt8]] = [:]
    /// Calls the DCP makes back into the AP before acknowledging one of
    /// ours, keyed by our tag. Each is (tag, input, output length).
    var nested: [UInt32: [(UInt32, [UInt8], UInt32)]] = [:]
    /// Outputs the AP wrote for the DCP's calls, by tag.
    var answers: [UInt32: [UInt8]] = [:]
    /// How our handler serves a DCP call.
    var handler: ((IOMFBLink<FakeDCP>, IOMFBCall) -> Void)? = nil

    // Our calls the DCP still owes an ACK, innermost last, with the DCP
    // calls it has yet to make before that ACK.
    private var pending: [(message: UInt64, tag: UInt32, record: UInt32, inLen: UInt32, outLen: UInt32,
                           queue: [(UInt32, [UInt8], UInt32)])] = []
    private var dcpCallPos: UInt32 = 0
    private var dcpCallsOutstanding: [(tag: UInt32, record: UInt32, inLen: UInt32, outLen: UInt32)] = []

    init(shm: UnsafeMutableRawPointer) {
        self.shm = shm
        inbox.append(UInt64(IOMFBMessage.linkVersion) << 16)        // INIT
    }

    func r32(_ o: UInt32) -> UInt32 { shm.loadUnaligned(fromByteOffset: Int(o), as: UInt32.self) }
    func w32(_ o: UInt32, _ v: UInt32) { shm.storeBytes(of: v, toByteOffset: Int(o), as: UInt32.self) }

    func send(_ m: UInt64) -> Bool {
        sent.append(m)
        switch IOMFBMessage.type(m) {
        case IOMFBMessage.typeControl:
            if sayReady { inbox.append(IOMFBMessage.typeReady | UInt64(IOMFBMessage.linkHash) << 16 | 0x40 << 48) }
        case IOMFBMessage.typeReady:
            inbox.append(IOMFBMessage.typeReady | UInt64(IOMFBMessage.linkHash) << 16 | 0x40 << 48)
        default:
            if IOMFBMessage.sub(m) == IOMFBMessage.subCall {
                let record = IOMFBLayout.transmit(owner: IOMFBMessage.owner(m), stream: IOMFBMessage.stream(m))
                    + IOMFBMessage.offset(m)
                let tag = r32(record), inLen = r32(record + 4), outLen = r32(record + 8)
                let input = (0..<Int(inLen)).map { shm.load(fromByteOffset: Int(record + 12) + $0, as: UInt8.self) }
                received.append((tag, input, IOMFBMessage.top(m)))
                pending.append((m, tag, record, inLen, outLen, nested[tag] ?? []))
                advance()
            } else {
                // The AP acknowledged one of the DCP's calls.
                guard let c = dcpCallsOutstanding.popLast() else { return true }
                answers[c.tag] = (0..<Int(c.outLen)).map {
                    shm.load(fromByteOffset: Int(c.record + 12 + c.inLen) + $0, as: UInt8.self)
                }
                if c.record >= IOMFBLayout.apRX { dcpCallPos = c.record - IOMFBLayout.apRX }
                advance()
            }
        }
        return true
    }

    /// Make the next DCP call the innermost pending call wants, or answer it.
    private func advance() {
        guard answerCalls, var p = pending.popLast() else { return }
        if !p.queue.isEmpty {
            let (tag, input, outLen) = p.queue.removeFirst()
            pending.append(p)
            // Nested in ours: the DCP writes it in the AP-owned rx region.
            let record = IOMFBLayout.apRX + dcpCallPos
            w32(record, tag); w32(record + 4, UInt32(input.count)); w32(record + 8, outLen)
            for (i, b) in input.enumerated() { shm.storeBytes(of: b, toByteOffset: Int(record + 12) + i, as: UInt8.self) }
            for i in 0..<Int(outLen) { shm.storeBytes(of: 0xee as UInt8, toByteOffset: Int(record + 12 + UInt32(input.count)) + i, as: UInt8.self) }
            dcpCallsOutstanding.append((tag, record, UInt32(input.count), outLen))
            let len = 12 + UInt32(input.count) + outLen
            dcpCallPos += (len + 0x3f) & ~0x3f
            inbox.append(IOMFBMessage.call(owner: 0, top: false, stream: 0,
                                           offset: record - IOMFBLayout.apRX, length: len))
            return
        }
        if let r = replies[p.tag] {
            for (i, b) in r.prefix(Int(p.outLen)).enumerated() {
                shm.storeBytes(of: b, toByteOffset: Int(p.record + 12 + p.inLen) + i, as: UInt8.self)
            }
        }
        inbox.append(IOMFBMessage.ack(of: p.message) | 0xbeef << 48)
    }

    /// A top-level call from the DCP on its own stream 1.
    func dcpCalls(_ tag: UInt32, input: [UInt8], outLen: UInt32) {
        let record = IOMFBLayout.receive(owner: 1, stream: 1)
        w32(record, tag); w32(record + 4, UInt32(input.count)); w32(record + 8, outLen)
        for (i, b) in input.enumerated() { shm.storeBytes(of: b, toByteOffset: Int(record + 12) + i, as: UInt8.self) }
        dcpCallsOutstanding.append((tag, record, UInt32(input.count), outLen))
        inbox.append(IOMFBMessage.call(owner: 1, top: true, stream: 1, offset: 0,
                                       length: 12 + UInt32(input.count) + outLen) | 0x1234 << 48)
    }

    func receive(timeoutMilliseconds: UInt64) -> UInt64? {
        if !sayInit, let first = inbox.first, IOMFBMessage.type(first) == 0 { inbox.removeFirst() }
        return inbox.isEmpty ? nil : inbox.removeFirst()
    }

    func serve(_ link: IOMFBLink<FakeDCP>, _ call: IOMFBCall) { handler?(link, call) }
    func trace(_ event: IOMFBEvent) { events.append(event) }
}

final class IOMFBLinkTests: XCTestCase {
    var memory: UnsafeMutableRawPointer!
    override func setUp() {
        memory = UnsafeMutableRawPointer.allocate(byteCount: Int(IOMFBLayout.size), alignment: 0x4000)
        memory.initializeMemory(as: UInt8.self, repeating: 0, count: Int(IOMFBLayout.size))
    }
    override func tearDown() { memory.deallocate() }

    let dva: UInt64 = 0x100_1000_0000

    func up(_ dcp: FakeDCP) -> IOMFBLink<FakeDCP> {
        let link = IOMFBLink(port: dcp, shm: memory, deviceAddress: dva)
        XCTAssertEqual(link.start(), .ok)
        return link
    }

    func testMessageFields() {
        // Values the FreeBSD driver put on the wire on the M6.
        XCTAssertEqual(IOMFBMessage.initAck(deviceAddress: dva), 0x40 | dva << 16)
        XCTAssertEqual(IOMFBMessage.apReady, 0x0004_0000_0000_0001)
        let m = IOMFBMessage.call(owner: 1, top: true, stream: 3, offset: 0x80, length: 0x1d)
        XCTAssertEqual(IOMFBMessage.type(m), 2)
        XCTAssertEqual(IOMFBMessage.owner(m), 1)
        XCTAssertTrue(IOMFBMessage.top(m))
        XCTAssertEqual(IOMFBMessage.stream(m), 3)
        XCTAssertEqual(IOMFBMessage.offset(m), 0x80)
        XCTAssertEqual(IOMFBMessage.length(m), 0x1d)
        // An ACK keeps owner, stream, top and AUX and drops offset and length.
        let ack = IOMFBMessage.ack(of: m | 0xabcd << 48)
        XCTAssertEqual(ack, 0xabcd_0000_0000_0f42 as UInt64)
        XCTAssertEqual(IOMFBMessage.tag("A401"), 0x4134_3031)
    }

    func testLayout() {
        XCTAssertEqual(IOMFBLayout.transmit(owner: 0, stream: 0), 0)
        XCTAssertEqual(IOMFBLayout.transmit(owner: 1, stream: 2), 0x30000)
        XCTAssertEqual(IOMFBLayout.receive(owner: 1, stream: 0), 0x40000)
        XCTAssertEqual(IOMFBLayout.receive(owner: 0, stream: 3), 0x78000)
        XCTAssertEqual(IOMFBLayout.sharedVariables + IOMFBLayout.sharedVariablesSize, UInt32(IOMFBLayout.size))
    }

    func testHandshake() {
        let dcp = FakeDCP(shm: memory)
        let link = up(dcp)
        XCTAssertEqual(link.firmwareLinkVersion, 0xd5)
        XCTAssertEqual(link.hash, IOMFBMessage.linkHash)
        XCTAssertEqual(link.alignment, 0x40)
        XCTAssertEqual(dcp.sent, [IOMFBMessage.initAck(deviceAddress: dva)])
        XCTAssertEqual(dcp.r32(12), 4)          // link state in the header
    }

    func testHandshakeWithoutInit() {
        // The M6 never says INIT: INIT_ACK goes out anyway.
        let dcp = FakeDCP(shm: memory)
        dcp.sayInit = false
        let link = up(dcp)
        XCTAssertFalse(link.initSeen)
        XCTAssertTrue(link.ready)
    }

    func testAPReadyWhenTheDCPSaysNothing() {
        let dcp = FakeDCP(shm: memory)
        dcp.sayReady = false
        let link = up(dcp)
        XCTAssertEqual(dcp.sent, [IOMFBMessage.initAck(deviceAddress: dva), IOMFBMessage.apReady])
        XCTAssertTrue(link.ready)
    }

    func testCallRoundTrip() {
        let dcp = FakeDCP(shm: memory)
        let link = up(dcp)
        let tag = IOMFBMessage.tag("A401")
        dcp.replies[tag] = [1, 0, 0, 0]
        var out = [UInt8](repeating: 0xff, count: 4)
        let r = out.withUnsafeMutableBytes { o in
            link.call(tag: tag, input: UnsafeRawBufferPointer(start: nil, count: 0), output: o)
        }
        XCTAssertEqual(r, .ok)
        XCTAssertEqual(out, [1, 0, 0, 0])
        XCTAssertEqual(dcp.received.count, 1)
        XCTAssertTrue(dcp.received[0].top)
        // The record went at offset 0 of AP stream 0, length 12 + 0 + 4.
        let m = dcp.sent.last!
        XCTAssertEqual(IOMFBMessage.offset(m), 0)
        XCTAssertEqual(IOMFBMessage.length(m), 16)
    }

    /// start_signal: the DCP calls start_hardware_boot back before it
    /// answers, and the AP issues its own calls nested inside that one.
    func testNestedCalls() {
        let dcp = FakeDCP(shm: memory)
        let link = up(dcp)
        let startSignal = IOMFBMessage.tag("A401"), hwBoot = IOMFBMessage.tag("D120")
        let createDFB = IOMFBMessage.tag("A357")
        dcp.nested[startSignal] = [(hwBoot, [], 4)]
        dcp.replies[startSignal] = [1, 0, 0, 0]
        var nestedResult = IOMFBResult.notReady
        dcp.handler = { link, call in
            XCTAssertEqual(call.tag, hwBoot)
            XCTAssertEqual(call.output.count, 4)
            XCTAssertEqual(call.output[0], 0)       // zeroed before the handler runs
            nestedResult = link.call(tag: createDFB, input: UnsafeRawBufferPointer(start: nil, count: 0),
                                     output: UnsafeMutableRawBufferPointer(start: nil, count: 0), within: call)
            call.output[0] = 1
        }
        var out = [UInt8](repeating: 0, count: 4)
        let r = out.withUnsafeMutableBytes {
            link.call(tag: startSignal, input: UnsafeRawBufferPointer(start: nil, count: 0), output: $0)
        }
        XCTAssertEqual(r, .ok)
        XCTAssertEqual(nestedResult, .ok)
        XCTAssertEqual(out[0], 1)
        XCTAssertEqual(dcp.answers[hwBoot], [1, 0, 0, 0])
        XCTAssertEqual(dcp.received.map { $0.tag }, [startSignal, createDFB])
        XCTAssertFalse(dcp.received[1].top)
        // The nested call went after the outer one, rounded to READY's 0x40.
        let nestedMessage = dcp.sent.first { IOMFBMessage.type($0) == 2 && !IOMFBMessage.top($0)
            && IOMFBMessage.sub($0) == 0 }!
        XCTAssertEqual(IOMFBMessage.offset(nestedMessage), 0x40)
        XCTAssertEqual(link.callbacks, 1)
    }

    func testTopLevelCallFromTheDCP() {
        let dcp = FakeDCP(shm: memory)
        let link = up(dcp)
        let powerstate = IOMFBMessage.tag("D576")
        var seen: [UInt8] = []
        dcp.handler = { _, call in
            seen = Array(call.input)
            call.output[0] = 7
        }
        dcp.dcpCalls(powerstate, input: [1, 1], outLen: 1)
        XCTAssertEqual(link.pump(), 1)
        XCTAssertEqual(seen, [1, 1])
        XCTAssertEqual(dcp.answers[powerstate], [7])
        let ack = dcp.sent.last!
        XCTAssertEqual(IOMFBMessage.sub(ack), 1)
        XCTAssertEqual(IOMFBMessage.owner(ack), 1)
        XCTAssertEqual(IOMFBMessage.stream(ack), 1)
        XCTAssertEqual(ack >> 48, 0x1234)
    }

    func testMalformedCallIsStillAcked() {
        let dcp = FakeDCP(shm: memory)
        let link = up(dcp)
        dcp.inbox.append(IOMFBMessage.call(owner: 1, top: true, stream: 0, offset: 0x7ff8, length: 0x20))
        link.pump()
        XCTAssertEqual(link.malformed, 1)
        XCTAssertEqual(IOMFBMessage.sub(dcp.sent.last!), 1)
    }

    func testNoAckMarksTheLinkBroken() {
        let dcp = FakeDCP(shm: memory)
        let link = up(dcp)
        dcp.answerCalls = false
        let r = link.call(tag: IOMFBMessage.tag("A401"), input: UnsafeRawBufferPointer(start: nil, count: 0),
                          output: UnsafeMutableRawBufferPointer(start: nil, count: 0), timeoutMilliseconds: 1)
        XCTAssertEqual(r, .timedOut)
        XCTAssertFalse(link.usable)
        // A late ACK brings it back.
        dcp.inbox.append(IOMFBMessage.ack(of: dcp.sent.last!))
        link.pump()
        XCTAssertTrue(link.usable)
    }

    func testTagTable() {
        XCTAssertEqual(IOMFBTagTable.count, 363)
        var n = 0
        IOMFBTags.forEach { _, _ in n += 1; return true }
        XCTAssertEqual(n, IOMFBTagTable.count)
        // The numbers the M6's 1223.0.12 firmware uses (HANDOVER-hdmi-t8152.md 8-9).
        XCTAssertEqual(IOMFBTags.entry(UInt8(ascii: "A"), named: "start_signal")?.tag, IOMFBMessage.tag("A401"))
        XCTAssertEqual(IOMFBTags.entry(UInt8(ascii: "A"), named: "set_digital_out_mode")?.tag, IOMFBMessage.tag("A413"))
        XCTAssertEqual(IOMFBTags.entry(UInt8(ascii: "A"), named: "setPowerState")?.tag, IOMFBMessage.tag("A484"))
        XCTAssertEqual(IOMFBTags.entry(UInt8(ascii: "D"), named: "hotPlug_notify_gated")?.tag, IOMFBMessage.tag("D575"))
        let swap = IOMFBTags.entry(UInt8(ascii: "A"), named: "swap_submit_dcp")!
        XCTAssertEqual(swap.inLength, 0x1d30)
        XCTAssertEqual(swap.outLength, 0xc)
        XCTAssertNil(IOMFBTags.entry(UInt8(ascii: "A"), named: "no_such_method"))
        XCTAssertTrue(IOMFBTags.is(IOMFBMessage.tag("D120"), "start_hardware_boot"))
        XCTAssertFalse(IOMFBTags.is(IOMFBMessage.tag("D121"), "start_hardware_boot"))
        var name = ""
        IOMFBTags.withName(of: IOMFBMessage.tag("D576")) { name = String(decoding: $0, as: UTF8.self) }
        XCTAssertEqual(name, "powerstate_notify")
    }
}

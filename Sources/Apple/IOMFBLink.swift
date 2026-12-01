// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// IOMFB link: the RPC transport the display coprocessor's framebuffer
// service runs on, RTKit endpoint 0x37. macOS's IOMobileFramebuffer calls
// methods in the DCP firmware ("A" calls, AP to DCP) and the firmware calls
// back ("D" calls), with calls nested inside each other to any depth.
//
// IOMFB RTKit/AFK link transport supporting both classic and 27.x framing:
//
//   - a 0xC0000 block of shared memory: four AP-owned and four DCP-owned
//     streams, each with a 0x8000 region per direction, and 0x40000 of
//     shared variables at 0x80000;
//   - a call record is {u32 tag, u32 in_len, u32 out_len, in, out}, written
//     into the caller's region; one mailbox word points at it and the
//     callee writes `out` in place and answers with an ACK;
//   - a message word is TYPE[1:0], SUB[7:6] (0 call, 1 ack), OWNER[8] (whose
//     stream: 0 AP, 1 DCP), TOP[9] (not nested), STREAM[15:10], OFF[31:16],
//     LEN[47:32] (exactly 12 + in + out), AUX[63:48] (echoed in the ACK);
//   - bring-up: the DCP may say INIT (type 0, version in 47:16); the AP sends
//     INIT_ACK = 0x40 | shm << 16 with a {u64 0, u32 0, u32 4} header at
//     shm+0; the DCP answers READY (type 1, a link hash in 47:16 and the
//     record alignment in 63:48). On the M6 no INIT comes, so INIT_ACK goes
//     out after a short wait regardless.
//
// Everything that touches hardware is behind `IOMFBPort`, so the host tests
// drive this file against a scripted DCP.

/// What the link needs from the machine. `send` must order the record
/// writes before the mailbox write (a `dsb`); `receive` returns only
/// endpoint 0x37's messages and keeps the coprocessor's other endpoints
/// answered while it waits — the DCP retrains the link through dptx-port
/// calls in the middle of an IOMFB call.
protocol IOMFBPort: AnyObject {
    func send(_ message: UInt64) -> Bool
    func receive(timeoutMilliseconds: UInt64) -> UInt64?
    /// A call from the DCP. `call.output` arrives zeroed; whatever the
    /// handler leaves there is the reply. Nested calls go through
    /// `link.call(..., within: call)`.
    func serve(_ link: IOMFBLink<Self>, _ call: IOMFBCall)
    /// One line of trace, for whoever is listening.
    func trace(_ event: IOMFBEvent)
}

enum IOMFBEvent {
    case initReceived(version: UInt32)
    case initAckSent(deviceAddress: UInt64)
    case ready(hash: UInt32, alignment: UInt32)
    case apReadySent
    case callOut(tag: UInt32, nested: Bool)
    case callIn(tag: UInt32, owner: UInt32, stream: UInt32, nested: Bool)
    case malformed(UInt64)
    case lateAck(UInt64)
    case ack(owner: UInt32, stream: UInt32, waiting: Int)
    case noAck(tag: UInt32)
}

/// A DCP-to-AP call being served.
struct IOMFBCall {
    let owner: UInt32
    let stream: UInt32
    let tag: UInt32
    let input: UnsafeRawBufferPointer
    let output: UnsafeMutableRawBufferPointer
}

enum IOMFBMessage {
    static let endpoint: UInt8 = 0x37

    static let typeControl: UInt64 = 0
    static let typeReady: UInt64 = 1
    static let typeRPC: UInt64 = 2
    static let subCall: UInt64 = 0
    static let subAck: UInt64 = 1

    static let linkVersion: UInt32 = 0xd5       // what the 27.2 kext speaks
    static let linkHash: UInt32 = 0x30ce96b7    // what the 27.2 kext expects

    static func type(_ m: UInt64) -> UInt64 { m & 3 }
    static func sub(_ m: UInt64) -> UInt64 { (m >> 6) & 3 }
    static func owner(_ m: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: (m >> 8) & 1) }
    static func top(_ m: UInt64) -> Bool { (m >> 9) & 1 != 0 }
    static func stream(_ m: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: (m >> 10) & 0x3f) }
    static func offset(_ m: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: (m >> 16) & 0xffff) }
    static func length(_ m: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: (m >> 32) & 0xffff) }
    /// Bits 47:16: the version in INIT, the hash in READY.
    static func word(_ m: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: m >> 16) }
    static func aux(_ m: UInt64) -> UInt64 { m & 0xffff_0000_0000_0000 }

    static func initAck(deviceAddress: UInt64) -> UInt64 { typeControl | 1 << 6 | deviceAddress << 16 }
    /// The AP's own READY, sent only when the DCP has not said one.
    static let apReady: UInt64 = typeReady | 4 << 48

    static func call(owner: UInt32, top: Bool, stream: UInt32, offset: UInt32, length: UInt32) -> UInt64 {
        typeRPC | UInt64(owner) << 8 | (top ? 1 << 9 : 0) | UInt64(stream) << 10
            | UInt64(offset) << 16 | UInt64(length) << 32
    }
    /// The answer to `m`: same owner, stream and top bit, AUX echoed, no
    /// offset or length.
    static func ack(of m: UInt64) -> UInt64 {
        typeRPC | subAck << 6 | (m & 0x200) | UInt64(owner(m)) << 8 | UInt64(stream(m)) << 10 | aux(m)
    }

    /// "A401" as the 32-bit tag the records carry, first letter highest.
    static func tag(_ s: StaticString) -> UInt32 {
        var v: UInt32 = 0
        s.withUTF8Buffer { b in for i in 0..<4 { v = v << 8 | UInt32(i < b.count ? b[i] : 0x20) } }
        return v
    }
}

/// Where everything sits in the shared block.
enum IOMFBLayout {
    static let size: UInt64 = 0xc0000
    static let region: UInt32 = 0x8000
    static let streams: UInt32 = 4
    static let apTX: UInt32 = 0x00000       // our top-level calls
    static let dcpTX: UInt32 = 0x20000      // our calls nested inside a DCP call
    static let dcpRX: UInt32 = 0x40000      // the DCP's top-level calls
    static let apRX: UInt32 = 0x60000       // the DCP's calls nested inside ours
    static let sharedVariables: UInt32 = 0x80000
    static let sharedVariablesSize: UInt32 = 0x40000
    static let header: UInt32 = 12

    /// Where the AP writes a call on stream (owner, s).
    static func transmit(owner: UInt32, stream s: UInt32) -> UInt32 {
        (owner == 0 ? apTX : dcpTX) + s * region
    }
    /// Where the DCP writes a call on stream (owner, s).
    static func receive(owner: UInt32, stream s: UInt32) -> UInt32 {
        (owner == 0 ? apRX : dcpRX) + s * region
    }
}

enum IOMFBResult: Equatable {
    case ok
    case notReady
    case noSpace
    case sendFailed
    case timedOut
    case unknownMethod
}

final class IOMFBLink<Port: IOMFBPort> {
    // Strong: Embedded Swift has no `unowned`, and a DCP and its link live
    // for the rest of the boot anyway.
    let port: Port
    let shm: UnsafeMutableRawPointer
    let deviceAddress: UInt64

    private(set) var initSeen = false
    private(set) var firmwareLinkVersion: UInt32 = 0
    private(set) var initAcked = false
    private(set) var ready = false
    private(set) var hash: UInt32 = 0
    private(set) var alignment: UInt32 = 4
    /// A call went unanswered; a late ACK clears it.
    private(set) var broken = false

    private(set) var calls = 0
    private(set) var callbacks = 0
    private(set) var malformed = 0

    static var maximumDepth: Int { 8 }
    private var depth = 0
    /// One-off raw RPC tracing for the HDMI link stall (2026-10-09).
    var traceRaw = false

    // Per (owner, stream): LIFO allocation in our transmit region, how many
    // of our calls are waiting on it, and whether the innermost one's ACK
    // has arrived.
    private var position = [UInt32](repeating: 0, count: 8)
    private var waiting = [Int](repeating: 0, count: 8)
    private var acked = [Bool](repeating: false, count: 8)

    init(port: Port, shm: UnsafeMutableRawPointer, deviceAddress: UInt64) {
        self.port = port
        self.shm = shm
        self.deviceAddress = deviceAddress
    }

    var usable: Bool { ready && !broken }

    private static func slot(_ owner: UInt32, _ s: UInt32) -> Int { Int(owner * 4 + s) }

    private func load32(_ offset: UInt32) -> UInt32 {
        UInt32(littleEndian: shm.loadUnaligned(fromByteOffset: Int(offset), as: UInt32.self))
    }
    private func store32(_ offset: UInt32, _ v: UInt32) {
        shm.storeBytes(of: v.littleEndian, toByteOffset: Int(offset), as: UInt32.self)
    }

    // MARK: - bring-up

    /// INIT (if it comes), INIT_ACK, READY. The memory must be zeroed and
    /// endpoint 0x37 started before this.
    func start(initTimeoutMilliseconds: UInt64 = 1000, readyTimeoutMilliseconds: UInt64 = 3000) -> IOMFBResult {
        if ready { return .ok }
        if !initSeen { _ = wait(timeoutMilliseconds: initTimeoutMilliseconds) { self.initSeen } }
        if !initAcked {
            // {u64 heap, u32 heap size, u32 link state 4}
            for i in 0..<4 { store32(UInt32(i * 4), 0) }
            store32(12, 4)
            guard port.send(IOMFBMessage.initAck(deviceAddress: deviceAddress)) else { return .sendFailed }
            port.trace(.initAckSent(deviceAddress: deviceAddress))
            initAcked = true
        }
        if wait(timeoutMilliseconds: readyTimeoutMilliseconds, until: { self.ready }) { return .ok }
        guard port.send(IOMFBMessage.apReady) else { return .sendFailed }
        port.trace(.apReadySent)
        return wait(timeoutMilliseconds: readyTimeoutMilliseconds) { self.ready } ? .ok : .timedOut
    }

    // MARK: - calls

    /// One AP-to-DCP call; `within` nests it inside the DCP call being
    /// served. Waits for the ACK, serving whatever the DCP calls meanwhile.
    /// `output` gets the reply.
    func call(tag: UInt32, input: UnsafeRawBufferPointer, output: UnsafeMutableRawBufferPointer,
              within outer: IOMFBCall? = nil, timeoutMilliseconds: UInt64 = 60_000) -> IOMFBResult {
        guard usable else { return .notReady }
        let owner = outer?.owner ?? 0
        let s = outer?.stream ?? 0
        let k = Self.slot(owner, s)
        let top = outer == nil && waiting[k] == 0
        let inLength = UInt32(input.count), outLength = UInt32(output.count)
        let length = IOMFBLayout.header + inLength + outLength
        let aligned = (length + alignment - 1) & ~(alignment - 1)
        let offset = position[k]
        guard length <= 0xffff, offset + aligned <= IOMFBLayout.region else { return .noSpace }

        let record = IOMFBLayout.transmit(owner: owner, stream: s) + offset
        store32(record, tag)
        store32(record + 4, inLength)
        store32(record + 8, outLength)
        if let base = input.baseAddress, inLength > 0 {
            (shm + Int(record + 12)).copyMemory(from: base, byteCount: Int(inLength))
        }
        (shm + Int(record + 12 + inLength)).initializeMemory(as: UInt8.self, repeating: 0, count: Int(outLength))

        position[k] = offset + aligned
        waiting[k] += 1
        acked[k] = false
        calls += 1
        port.trace(.callOut(tag: tag, nested: !top))
        var result = IOMFBResult.ok
        if !port.send(IOMFBMessage.call(owner: owner, top: top, stream: s, offset: offset, length: length)) {
            result = .sendFailed
        } else if !wait(timeoutMilliseconds: timeoutMilliseconds, until: { self.acked[k] }) {
            port.trace(.noAck(tag: tag))
            broken = true
            result = .timedOut
        }
        acked[k] = false
        waiting[k] -= 1
        position[k] = offset
        if result == .ok, let base = output.baseAddress, outLength > 0 {
            base.copyMemory(from: shm + Int(record + 12 + inLength), byteCount: Int(outLength))
        }
        return result
    }

    /// Serve whatever the DCP has already sent; the number of messages.
    @discardableResult
    func pump() -> Int {
        var n = 0
        while let m = port.receive(timeoutMilliseconds: 0) { process(m); n += 1 }
        return n
    }

    /// Process messages until `done` holds or nothing comes for the timeout.
    private func wait(timeoutMilliseconds: UInt64, until done: () -> Bool) -> Bool {
        while !done() {
            guard let m = port.receive(timeoutMilliseconds: timeoutMilliseconds) else { return done() }
            process(m)
        }
        return true
    }

    private func process(_ m: UInt64) {
        switch IOMFBMessage.type(m) {
        case IOMFBMessage.typeControl:
            if IOMFBMessage.sub(m) == 0 {
                initSeen = true
                firmwareLinkVersion = IOMFBMessage.word(m)
                port.trace(.initReceived(version: firmwareLinkVersion))
            } else {
                malformed += 1; port.trace(.malformed(m))
            }
        case IOMFBMessage.typeReady:
            hash = IOMFBMessage.word(m)
            alignment = max(UInt32(truncatingIfNeeded: m >> 48), 4)
            ready = true
            port.trace(.ready(hash: hash, alignment: alignment))
        case IOMFBMessage.typeRPC:
            let owner = IOMFBMessage.owner(m), s = IOMFBMessage.stream(m)
            guard s < IOMFBLayout.streams else { malformed += 1; port.trace(.malformed(m)); return }
            let k = Self.slot(owner, s)
            switch IOMFBMessage.sub(m) {
            case IOMFBMessage.subCall:
                serve(m)
            case IOMFBMessage.subAck:
                if traceRaw { port.trace(.ack(owner: owner, stream: s, waiting: Int(waiting[k]))) }
                if waiting[k] == 0 {
                    port.trace(.lateAck(m))
                    broken = false
                } else {
                    acked[k] = true
                }
            default:
                malformed += 1; port.trace(.malformed(m))
            }
        default:
            malformed += 1; port.trace(.malformed(m))
        }
    }

    /// One DCP-to-AP call. Always acknowledged, even a malformed one: an
    /// unanswered call wedges the stream for good.
    private func serve(_ m: UInt64) {
        let owner = IOMFBMessage.owner(m), s = IOMFBMessage.stream(m)
        let offset = IOMFBMessage.offset(m), length = IOMFBMessage.length(m)
        defer { _ = port.send(IOMFBMessage.ack(of: m)) }
        guard length >= IOMFBLayout.header, offset + length <= IOMFBLayout.region else {
            malformed += 1; port.trace(.malformed(m)); return
        }
        let record = IOMFBLayout.receive(owner: owner, stream: s) + offset
        let tag = load32(record)
        let inLength = load32(record + 4), outLength = load32(record + 8)
        guard UInt64(IOMFBLayout.header) + UInt64(inLength) + UInt64(outLength) == UInt64(length) else {
            malformed += 1; port.trace(.malformed(m)); return
        }
        callbacks += 1
        port.trace(.callIn(tag: tag, owner: owner, stream: s, nested: !IOMFBMessage.top(m)))
        let output = UnsafeMutableRawBufferPointer(start: shm + Int(record + 12 + inLength), count: Int(outLength))
        output.initializeMemory(as: UInt8.self, repeating: 0)
        guard depth < Self.maximumDepth else { return }
        depth += 1
        port.serve(self, IOMFBCall(
            owner: owner, stream: s, tag: tag,
            input: UnsafeRawBufferPointer(start: shm + Int(record + 12), count: Int(inLength)),
            output: output))
        depth -= 1
    }
}

// MARK: - the tag table

/// Lookups in `IOMFBTagTable`, the per-firmware method list. Tags move
/// between firmware builds; code names methods and asks here.
enum IOMFBTags {
    struct Entry {
        let tag: UInt32
        let inLength: UInt32       // 0xffff: variable
        let outLength: UInt32
        /// Offsets of the class and method names inside the table text.
        let classRange: Range<Int>
        let methodRange: Range<Int>
    }

    /// Walk the table; stop when `body` returns false.
    static func forEach(_ body: (Entry, UnsafeBufferPointer<UInt8>) -> Bool) {
        IOMFBTagTable.text.withUTF8Buffer { t in
            var i = 0
            while i < t.count {
                var lineEnd = i
                while lineEnd < t.count && t[lineEnd] != 0x0a { lineEnd += 1 }
                var j = i
                i = lineEnd + 1
                // No array per line: this runs on every lookup, heap or not.
                guard let f0 = field(t, &j, lineEnd), f0.count == 4,
                      let f1 = field(t, &j, lineEnd), let f2 = field(t, &j, lineEnd),
                      let f3 = field(t, &j, lineEnd), let f4 = field(t, &j, lineEnd) else { continue }
                var tag: UInt32 = 0
                for p in f0 { tag = tag << 8 | UInt32(t[p]) }
                let e = Entry(tag: tag, inLength: hex(t, f1), outLength: hex(t, f2),
                              classRange: f3, methodRange: f4)
                if !body(e, t) { return }
            }
        }
    }

    private static func field(_ t: UnsafeBufferPointer<UInt8>, _ j: inout Int, _ end: Int) -> Range<Int>? {
        while j < end && t[j] == 0x20 { j += 1 }
        let start = j
        while j < end && t[j] != 0x20 { j += 1 }
        return j > start ? start..<j : nil
    }

    private static func hex(_ t: UnsafeBufferPointer<UInt8>, _ r: Range<Int>) -> UInt32 {
        var v: UInt32 = 0
        for p in r {
            let c = t[p]
            let d: UInt8 = c >= 0x61 ? c - 0x61 + 10 : c >= 0x41 ? c - 0x41 + 10 : c - 0x30
            v = v << 4 | UInt32(d)
        }
        return v
    }

    static func entry(_ tag: UInt32) -> Entry? {
        var found: Entry? = nil
        forEach { e, _ in
            if e.tag == tag { found = e; return false }
            return true
        }
        return found
    }

    /// The first method of that name called in direction `dir` ("A" or
    /// "D"), as the firmware numbers it.
    static func entry(_ dir: UInt8, named name: StaticString) -> Entry? {
        var found: Entry? = nil
        name.withUTF8Buffer { n in
            forEach { e, t in
                guard UInt8(truncatingIfNeeded: e.tag >> 24) == dir, e.methodRange.count == n.count else { return true }
                for i in 0..<n.count where t[e.methodRange.lowerBound + i] != n[i] { return true }
                found = e
                return false
            }
        }
        return found
    }

    /// Does the tag name this method? For dispatching callbacks by name.
    static func `is`(_ tag: UInt32, _ name: StaticString) -> Bool {
        guard let e = entry(UInt8(truncatingIfNeeded: tag >> 24), named: name) else { return false }
        return e.tag == tag
    }

    /// The method's name, or nothing for a tag this firmware does not have.
    static func withName(of tag: UInt32, _ body: (UnsafeBufferPointer<UInt8>) -> Void) {
        forEach { e, t in
            guard e.tag == tag else { return true }
            body(UnsafeBufferPointer(rebasing: t[e.methodRange]))
            return false
        }
    }
}

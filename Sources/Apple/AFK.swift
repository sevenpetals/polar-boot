// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// AFK: the transport Apple's display and input coprocessors run on top of
// RTKit. Where RTKit carries one 64-bit word at a time, AFK sets up a pair
// of ring buffers in memory the coprocessor can reach and uses the mailbox
// only to say "there is something new". Layout follows m1n1's src/afk.c.
//
// Bring-up is a conversation of its own:
//   host   INIT          "start this endpoint"
//   device INIT_ACK
//   device GETBUF        asks for a block of memory, with a tag
//   host   GETBUF_ACK    the device address of what we allocated
//   device INIT_TX/RX    where each ring sits inside that block
//   host   START         once both are known
//   device START_ACK

import _Volatile

enum AFKMessage {
    // The type is the top 16 bits.
    static func type(of message: UInt64) -> UInt16 { UInt16(truncatingIfNeeded: message >> 48) }
    static func message(type: UInt16, _ payload: UInt64 = 0) -> UInt64 {
        UInt64(type) << 48 | payload
    }

    static let initialize: UInt16 = 0x80
    /// INIT's low bits as iBoot sends them: "classic" framing (outer EPIC
    /// header + sub-header). A bare INIT gets AFK-EP v2 native framing
    /// instead (AFKNative) — FreeBSD apple_dcp_afk.c RBEP_INIT_CLASSIC.
    static let initializeClassic: UInt64 = 0x8
    static let initializeAck: UInt16 = 0xa0
    static let getBuffer: UInt16 = 0x89
    static let getBufferAck: UInt16 = 0xa1
    static let initializeTX: UInt16 = 0x8a
    static let initializeRX: UInt16 = 0x8b
    static let start: UInt16 = 0xa3
    static let startAck: UInt16 = 0x86
    static let send: UInt16 = 0xa2
    static let receive: UInt16 = 0x85
    static let shutdown: UInt16 = 0xc0
    static let shutdownAck: UInt16 = 0xc1

    /// Sizes and offsets are in 64-byte blocks.
    static let blockShift: UInt64 = 6

    static func bufferSize(_ m: UInt64) -> UInt64 { ((m >> 16) & 0xffff) << blockShift }
    static func bufferTag(_ m: UInt64) -> UInt64 { m & 0xffff }
    static func bufferAck(deviceAddress: UInt64) -> UInt64 {
        message(type: getBufferAck, deviceAddress & 0xffff_ffff_ffff)
    }
    static func ringOffset(_ m: UInt64) -> UInt64 { ((m >> 32) & 0xffff) << blockShift }
    static func ringSize(_ m: UInt64) -> UInt64 { ((m >> 16) & 0xffff) << blockShift }
    static func ringTag(_ m: UInt64) -> UInt64 { m & 0xffff }
    static func writePointer(_ m: UInt64) -> UInt64 { m & 0xffff_ffff }
}

/// One ring: a header of three fields — size (and version), read pointer,
/// write pointer — one `stride` apart, then the data. The stride is 64 bytes
/// on most endpoints and 128 on others (a DCPEXT's native ep 0x2a, and the
/// t8142 DCP: FreeBSD apple_dcp_afk.c), so it is read from each ring:
/// (ring size - capacity) / 3. It also aligns the entries. Both pointers are
/// byte offsets into the data.
struct AFKRing {
    let header: UInt64            // physical address, as the CPU sees it
    var size: UInt64 = 0
    var stride: UInt64 = 64

    private func word(_ offset: UInt64) -> VolatileMappedRegister<UInt32> {
        .init(unsafeBitPattern: UInt(header + offset))
    }
    var capacity: UInt32 { word(0).load() }
    var readPointer: UInt32 {
        get { word(stride).load() } nonmutating set { word(stride).store(newValue) }
    }
    var writePointer: UInt32 {
        get { word(2 * stride).load() } nonmutating set { word(2 * stride).store(newValue) }
    }
    var data: UInt64 { header + 3 * stride }
}

/// A queue entry: 16-byte header then the payload, padded to 64 bytes.
struct AFKEntry {
    static let magic: UInt32 = 0x2050_4f49        // "IOP " little-endian
    let address: UInt64
    private func word(_ i: UInt64) -> UInt32 {
        VolatileMappedRegister<UInt32>(unsafeBitPattern: UInt(address + i * 4)).load()
    }
    var isValid: Bool { word(0) == Self.magic }
    var size: UInt32 { word(1) }
    var channel: UInt32 { word(2) }
    var type: UInt32 { word(3) }
    var payload: UInt64 { address + 16 }
    /// Bytes this entry takes in a ring whose entries align to `align`.
    func stride(_ align: UInt64) -> UInt64 { (16 + UInt64(size) + align - 1) & ~(align - 1) }
}

final class AFK {
    let rtkit: RTKit
    let endpoint: UInt8
    private(set) var tx = AFKRing(header: 0)
    private(set) var rx = AFKRing(header: 0)
    private(set) var txReady = false
    private(set) var rxReady = false
    private(set) var running = false
    private var tag: UInt64 = 0
    private var bufferPhysical: UInt64 = 0
    private var bufferDevice: UInt64 = 0
    private var bufferSize: UInt64 = 0
    var verbose: Bool

    init(rtkit: RTKit, endpoint: UInt8, verbose: Bool = true) {
        self.rtkit = rtkit
        self.endpoint = endpoint
        self.verbose = verbose
    }

    private func log(_ s: StaticString) {
        guard verbose else { return }
        Console.write("  afk["); Console.writeHex(UInt64(endpoint), digits: 2)
        Console.write("]: "); Console.writeLine(s)
    }

    /// Run the bring-up conversation until both rings are live. `classic`
    /// picks the framing the endpoint will speak (see `initializeClassic`).
    /// A message for another endpoint on the same mailbox goes to `other`
    /// rather than being dropped: on a DCP the IOMFB link (0x37) and the
    /// other AFK endpoints keep talking while this one comes up.
    ///
    /// Never sent here: SHUTDOWN. An endpoint this boot never started must
    /// not get one — DCPEXT1's firmware asserts on it
    /// (observed on DCPEXT1 firmware).
    func start(timeoutMilliseconds: UInt64 = 2000, classic: Bool = false,
               other: (UInt64, UInt8) -> Void = { _, _ in }) -> Bool {
        rtkit.start(endpoint: endpoint)
        Timer.delay(microseconds: 10_000)        // let the endpoint come up
        let flags = classic ? AFKMessage.initializeClassic : 0
        guard rtkit.send(AFKMessage.message(type: AFKMessage.initialize, flags), endpoint: endpoint) else {
            return false
        }
        // Poll in slices: one long receive would spend the whole budget
        // waiting for a single message and miss the rest of the exchange.
        let deadline = Timer.now &+ Timer.ticks(milliseconds: timeoutMilliseconds)
        while !running {
            if Timer.now > deadline { log("timed out bringing the rings up"); return false }
            guard let m = rtkit.receive(timeoutMilliseconds: 20) else { continue }
            if m.endpoint != endpoint { other(m.message, m.endpoint); continue }
            if !handle(m.message) { return false }
        }
        return true
    }

    /// One message from the endpoint's side of the mailbox.
    @discardableResult
    func handle(_ message: UInt64) -> Bool {
        switch AFKMessage.type(of: message) {
        case AFKMessage.initializeAck:
            return true
        case AFKMessage.getBuffer:
            let size = AFKMessage.bufferSize(message)
            tag = AFKMessage.bufferTag(message)
            guard let buffer = rtkit.allocateDeviceBuffer(bytes: size) else {
                log("could not allocate the shared block"); return false
            }
            bufferPhysical = buffer.physical.raw
            bufferDevice = buffer.deviceAddress
            bufferSize = size
            if verbose {
                Console.write("  afk["); Console.writeHex(UInt64(endpoint), digits: 2)
                Console.write("]: block "); Console.writeHex(size, digits: 6)
                Console.write(" at "); Console.writeHex(bufferDevice, digits: 10)
                Console.write(" -> "); Console.writeHex(bufferPhysical, digits: 10); Console.putByte(0x0a)
            }
            return rtkit.send(AFKMessage.bufferAck(deviceAddress: bufferDevice), endpoint: endpoint)
        case AFKMessage.initializeTX, AFKMessage.initializeRX:
            guard AFKMessage.ringTag(message) == tag else { log("ring tag mismatch"); return false }
            let offset = AFKMessage.ringOffset(message)
            let size = AFKMessage.ringSize(message)
            let isReceive = AFKMessage.type(of: message) == AFKMessage.initializeRX
            var ring = AFKRing(header: bufferPhysical + offset)
            let cap = UInt64(ring.capacity)
            guard cap < size, (size - cap) % 3 == 0, (size - cap) / 3 == 64 || (size - cap) / 3 == 128 else {
                log("ring header is not 3 x 64 or 3 x 128"); return false
            }
            ring.stride = (size - cap) / 3
            ring.size = cap
            if isReceive { rx = ring; rxReady = true } else { tx = ring; txReady = true }
            if verbose {
                Console.write("  afk["); Console.writeHex(UInt64(endpoint), digits: 2)
                Console.write(isReceive ? "]: rx ring " : "]: tx ring ")
                Console.writeHex(ring.header, digits: 10)
                Console.write(" size "); Console.writeHex(ring.size, digits: 6); Console.putByte(0x0a)
            }
            if txReady && rxReady {
                return rtkit.send(AFKMessage.message(type: AFKMessage.start), endpoint: endpoint)
            }
            return true
        case AFKMessage.startAck:
            running = true
            log("rings up")
            return true
        case AFKMessage.receive:
            return true                      // there is data; the reader will find it
        case AFKMessage.shutdown, AFKMessage.shutdownAck:
            running = false
            return true
        default:
            return true
        }
    }

    /// The next entry the coprocessor left for us, if any.
    func receive() -> AFKEntry? {
        guard running, rx.header != 0 else { return nil }
        let read = rx.readPointer
        if read == rx.writePointer { return nil }
        var entry = AFKEntry(address: rx.data + UInt64(read))
        if !entry.isValid || UInt64(read) + entry.stride(rx.stride) > rx.size {
            // Entries never straddle the end; the writer wraps instead.
            entry = AFKEntry(address: rx.data)
            guard entry.isValid else { return nil }
            rx.readPointer = 0
        }
        return entry
    }

    /// Write one entry into the transmit ring and ring the doorbell. Mirrors
    /// m1n1/FreeBSD `dcp_afk_tx`: a 16-byte `afk_qe` header then the payload,
    /// the whole thing advanced to the 64-byte stride; a payload that would
    /// run off the end restarts the entry at the ring base (the reader wraps
    /// the same way). Returns false if the ring is full or not up.
    @discardableResult
    func send(channel: UInt32, type: UInt32, _ payload: UnsafeRawBufferPointer) -> Bool {
        guard running, tx.header != 0, let base = UnsafeMutableRawPointer(bitPattern: UInt(tx.data))
        else { return false }
        let stride = tx.stride
        let size = UInt64(payload.count)
        let bufsz = tx.size
        let rptr = UInt64(tx.readPointer)
        var wptr = UInt64(tx.writePointer)
        let adv = (16 + size + stride - 1) & ~(stride - 1)
        // Space check, as dcp_afk_tx: do not overrun the reader.
        if wptr < rptr && adv >= rptr - wptr { return false }
        if wptr >= rptr {
            let tail = bufsz - wptr
            if !(adv < tail || (adv == tail && rptr != 0)) && adv >= rptr { return false }
        }

        func writeQE(_ at: UInt64) {
            let p = base + Int(at)
            p.storeBytes(of: AFKEntry.magic.littleEndian, toByteOffset: 0, as: UInt32.self)
            p.storeBytes(of: UInt32(truncatingIfNeeded: size).littleEndian, toByteOffset: 4, as: UInt32.self)
            p.storeBytes(of: channel.littleEndian, toByteOffset: 8, as: UInt32.self)
            p.storeBytes(of: type.littleEndian, toByteOffset: 12, as: UInt32.self)
        }
        writeQE(wptr)
        wptr += 16
        if size > bufsz - wptr {              // the payload would wrap: restart at 0
            writeQE(0)
            wptr = 16
        }
        if let src = payload.baseAddress, size > 0 {
            (base + Int(wptr)).copyMemory(from: src, byteCount: Int(size))
        }
        wptr = (wptr + size + stride - 1) & ~(stride - 1)
        if wptr >= bufsz { wptr = 0 }
        CPU.dsb()                             // the entry before the doorbell
        tx.writePointer = UInt32(truncatingIfNeeded: wptr)
        CPU.dsb()
        return rtkit.send(AFKMessage.message(type: AFKMessage.send, wptr), endpoint: endpoint)
    }

    /// Hand an entry back once it has been read.
    func advance(past entry: AFKEntry) {
        var next = UInt64(rx.readPointer) + entry.stride(rx.stride)
        if next >= rx.size { next = 0 }
        rx.readPointer = UInt32(truncatingIfNeeded: next)
        rtkit.send(AFKMessage.message(type: AFKMessage.receive, next), endpoint: endpoint)
    }

    func describe() {
        Console.write("  endpoint "); Console.writeHex(UInt64(endpoint), digits: 2)
        Console.write(running ? "  running" : "  not running")
        Console.write("  block "); Console.writeHex(bufferSize, digits: 6)
        Console.putByte(0x0a)
        if txReady {
            Console.write("    tx "); Console.writeHex(tx.header, digits: 10)
            Console.write(" size "); Console.writeHex(tx.size, digits: 6)
            Console.write(" r "); Console.writeDecimal(UInt64(tx.readPointer))
            Console.write(" w "); Console.writeDecimal(UInt64(tx.writePointer)); Console.putByte(0x0a)
        }
        if rxReady {
            Console.write("    rx "); Console.writeHex(rx.header, digits: 10)
            Console.write(" size "); Console.writeHex(rx.size, digits: 6)
            Console.write(" r "); Console.writeDecimal(UInt64(rx.readPointer))
            Console.write(" w "); Console.writeDecimal(UInt64(rx.writePointer)); Console.putByte(0x0a)
        }
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The system management controller, reached over RTKit endpoint 0x20. It
// owns power, fans, charging and a few hundred named keys; reading one is
// the smallest end-to-end proof that the whole mailbox stack works.
//
// A message is one 64-bit word: TYPE[7:0], ID[15:12], SIZE[23:16],
// KEY[63:32]. Replies carry RESULT[7:0], ID[15:12], SIZE[31:16],
// VALUE[63:32]. Values of four bytes or fewer come back inline, so a small
// read needs no shared buffer at all. A write always goes through the
// shared buffer: the bytes first, then WRITE_KEY with their count.

import _Volatile

final class SMC {
    static let endpoint: UInt8 = 0x20
    static let typeReadKey: UInt8 = 0x10
    static let typeWriteKey: UInt8 = 0x11
    static let typeGetKeyByIndex: UInt8 = 0x12
    static let typeGetKeyInfo: UInt8 = 0x13
    static let typeInitialize: UInt8 = 0x17
    static let typeNotification: UInt8 = 0x18

    let rtkit: RTKit
    /// Where the controller put the buffer it shares with us.
    private(set) var sharedMemory: UInt64 = 0
    private var nextID: UInt64 = 0
    /// Cleared when the buffer address is not where the tree says the
    /// SRAM is; `write` stores to it.
    var writesAllowed = true

    init(rtkit: RTKit) { self.rtkit = rtkit }

    static func message(type: UInt8, id: UInt64, size: UInt64 = 0, key: UInt32 = 0) -> UInt64 {
        UInt64(type) | (id & 0xf) << 12 | (size & 0xff) << 16 | UInt64(key) << 32
    }
    static func result(_ m: UInt64) -> (result: UInt8, id: UInt64, size: UInt64, value: UInt64) {
        (UInt8(truncatingIfNeeded: m), (m >> 12) & 0xf, (m >> 16) & 0xffff, m >> 32)
    }
    /// Four ASCII characters, most significant first: "NTAP" and friends.
    static func key(_ s: StaticString) -> UInt32 {
        var v: UInt32 = 0
        s.withUTF8Buffer { b in
            for i in 0..<4 { v = v << 8 | UInt32(i < b.count ? b[i] : 0x20) }
        }
        return v
    }

    /// Start the endpoint; the controller answers with its buffer address.
    func start(timeoutMilliseconds: UInt64 = 1000) -> Bool {
        rtkit.start(endpoint: Self.endpoint)
        // A live SMC (t8152: iBoot's session) can still have something
        // queued for the endpoint from before; taken for the reply below it
        // would become the buffer address. Drain it first.
        while rtkit.receive(timeoutMilliseconds: 20) != nil {}
        let id = nextID & 0xf
        nextID += 1
        guard rtkit.send(Self.message(type: Self.typeInitialize, id: id), endpoint: Self.endpoint) else {
            return false
        }
        // The first thing back is the shared buffer's address, not a reply.
        guard let m = rtkit.receive(timeoutMilliseconds: timeoutMilliseconds) else { return false }
        sharedMemory = m.message
        return true
    }

    private func command(_ message: UInt64, timeoutMilliseconds: UInt64 = 1000)
        -> (result: UInt8, id: UInt64, size: UInt64, value: UInt64)? {
        let id = (message >> 12) & 0xf
        guard rtkit.send(message, endpoint: Self.endpoint) else { return nil }
        let deadline = Timer.now &+ Timer.ticks(milliseconds: timeoutMilliseconds)
        while Timer.now < deadline {
            guard let m = rtkit.receive(timeoutMilliseconds: timeoutMilliseconds) else { return nil }
            let r = Self.result(m.message)
            if r.result == Self.typeNotification { continue }      // unsolicited
            if r.id == id { return r }
        }
        return nil
    }

    /// Read a key of four bytes or fewer; the value arrives inline.
    func read(key: UInt32, size: UInt64 = 4) -> (result: UInt8, size: UInt64, value: UInt64)? {
        let id = nextID & 0xf
        nextID += 1
        guard let r = command(Self.message(type: Self.typeReadKey, id: id, size: size, key: key)) else {
            return nil
        }
        return (r.result, r.size, r.value)
    }

    /// Write a key of up to 32 bytes: the bytes into the shared buffer as
    /// whole 32-bit words (the SRAM may not take narrower stores, and it
    /// must be Device-nGnRnE — a posted store to it never completes, which
    /// is what the MMIO windows are mapped as), then WRITE_KEY.
    func write(key: UInt32, bytes: UnsafeRawBufferPointer) -> UInt8? {
        guard writesAllowed, sharedMemory != 0, bytes.count > 0, bytes.count <= 32 else { return nil }
        var i = 0
        while i < bytes.count {
            var w: UInt32 = 0
            for j in 0..<4 where i + j < bytes.count { w |= UInt32(bytes[i + j]) << (8 * UInt32(j)) }
            VolatileMappedRegister<UInt32>(unsafeBitPattern: UInt(sharedMemory) + UInt(i)).store(w)
            i += 4
        }
        CPU.dsb()
        let id = nextID & 0xf
        nextID += 1
        let m = Self.message(type: Self.typeWriteKey, id: id, size: UInt64(bytes.count), key: key)
        return command(m)?.result
    }

    /// The key at an index in the controller's own table. Keys travel to the
    /// controller most significant byte first but come back the other way
    /// round, so swap it into the same convention `read` takes.
    func key(atIndex index: UInt32) -> UInt32? {
        let id = nextID & 0xf
        nextID += 1
        guard let r = command(Self.message(type: Self.typeGetKeyByIndex, id: id, key: index)),
              r.result == 0 else { return nil }
        return UInt32(truncatingIfNeeded: r.value).byteSwapped
    }

    static func writeKeyName(_ key: UInt32) {
        for shift in [24, 16, 8, 0] {
            let c = UInt8(truncatingIfNeeded: key >> UInt32(shift))
            Console.putByte(c >= 0x20 && c < 0x7f ? c : UInt8(ascii: "."))
        }
    }
}

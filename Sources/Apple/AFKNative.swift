// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// AFK "native" framing (AFK-EP v2): what a DCP endpoint speaks when the AP's
// INIT carries no classic flag (bit 3) — and polar-boot's AFK.start sends a
// bare INIT, so this is what the DCPEXTs answer in. Each ring entry's payload
// is one native packet:
//
//   +0x00 u8  seq/tag       +0x02 u16 channel     +0x04 u32 len (0x10 + payload)
//   +0x08 u64 timestamp     +0x10 u8  type        +0x11 u8  kind (0 report,
//   1 command, 2 response)  +0x12 u8  internal    then the payload at +0x18
//
// A service announces itself as a kind-0 type-0x11 report with its name at
// +0x18 ("dcpdptx-port-epic:0") and is opened by answering a 0x12 report on
// that channel; 0x14 is "terminated", answered 0x13. An AP command is kind 1
// with +0x10 = 0xc0, the tag again at +0x19, the message length at +0x1c and
// the DCPAVIPC message (0x40 header + body, exactly 0x40 + its declared body
// length or the firmware answers 0xe0000001) at +0x20; the reply is kind 2
// with the same tag at +0x19, status at +0x1c, the message back at +0x20. A
// firmware call is kind 1 with the DCPAVIPC message at +0x20 (index at
// +0x24, body length at +0x28, body at +0x60); it is answered by the same
// packet as kind 2, internal 0, +0x1c = 0 and our body at +0x60.
//
// Native AFK ring framing used by DCPEXT0/1 on Apple t8152.
// Verified on M6 DCPEXT0/1 on
// 2026-10-09. Classic framing opens only the channel of the AP's first frame;
// native gives every published port its own Open.

enum AFKNative {
    static let headerSize = 0x18
    static let messageOffset = 0x20           // a command's / reply's DCPAVIPC message
    static let callBodyOffset = 0x60          // a firmware call's body (0x20 + 0x40)

    static let kindReport: UInt8 = 0
    static let kindCommand: UInt8 = 1
    static let kindResponse: UInt8 = 2

    static let typePublish: UInt8 = 0x11
    static let typeOpen: UInt8 = 0x12
    static let typeClose: UInt8 = 0x13
    static let typeTerminated: UInt8 = 0x14
    static let typeCommand: UInt8 = 0xc0

    /// What a received packet is.
    enum Packet: Equatable {
        case publish(channel: UInt16, nameOffset: Int, nameLength: Int)
        case terminated(channel: UInt16)
        case response(channel: UInt16, tag: UInt8, status: UInt32)
        case call(channel: UInt16, index: UInt32, bodyLength: Int)
        case other(channel: UInt16, type: UInt8, kind: UInt8)
        case malformed
    }

    static func parse(_ p: UnsafeRawBufferPointer) -> Packet {
        guard p.count >= headerSize else { return .malformed }
        let ch = u16(p, 2)
        let type = p[0x10], kind = p[0x11]
        switch (kind, type) {
        case (kindReport, typePublish):
            let n = max(0, min(32, p.count - headerSize))
            var len = 0
            while len < n && p[headerSize + len] != 0 { len += 1 }
            return .publish(channel: ch, nameOffset: headerSize, nameLength: len)
        case (kindReport, typeTerminated):
            return .terminated(channel: ch)
        case (kindResponse, _):
            guard p.count >= messageOffset else { return .malformed }
            return .response(channel: ch, tag: p[0x19], status: u32(p, 0x1c))
        case (kindCommand, _):
            guard p.count >= callBodyOffset else { return .other(channel: ch, type: type, kind: kind) }
            let blen = min(Int(u32(p, 0x28)), p.count - callBodyOffset)
            return .call(channel: ch, index: u32(p, 0x24), bodyLength: max(blen, 0))
        default:
            return .other(channel: ch, type: type, kind: kind)
        }
    }

    /// The Open (0x12) or Close (0x13) report for `channel`: 0x18 bytes.
    static func report(into b: UnsafeMutableRawBufferPointer, channel: UInt16, type: UInt8) -> Int {
        guard b.count >= headerSize else { return 0 }
        for i in 0..<headerSize { b[i] = 0 }
        put16(b, 2, channel)
        put32(b, 4, 0x10)
        b[0x10] = type
        b[0x11] = kindReport
        b[0x12] = 1
        return headerSize
    }

    /// An AP command on `channel` carrying `message` (a DCPAVIPC 0x40 header
    /// + body, already exactly the declared length). Returns the packet length.
    static func command(into b: UnsafeMutableRawBufferPointer, channel: UInt16, tag: UInt8,
                        message: UnsafeRawBufferPointer) -> Int {
        let n = messageOffset + message.count
        guard b.count >= n else { return 0 }
        for i in 0..<messageOffset { b[i] = 0 }
        b[0] = tag
        put16(b, 2, channel)
        put32(b, 4, UInt32(0x10 + 8 + message.count))
        b[0x10] = typeCommand
        b[0x11] = kindCommand
        b[0x19] = tag
        put32(b, 0x1c, UInt32(message.count))
        for i in 0..<message.count { b[messageOffset + i] = message[i] }
        return n
    }

    /// The reply to a firmware call: the call copied, kind 2, internal 0,
    /// status 0, body left for the answerer at +0x60. `reply` must be at least
    /// as long as `call`. Returns the reply length.
    static func callReply(into reply: UnsafeMutableRawBufferPointer, call: UnsafeRawBufferPointer) -> Int {
        guard reply.count >= call.count, call.count >= headerSize else { return 0 }
        for i in 0..<call.count { reply[i] = call[i] }
        reply[0x11] = kindResponse
        reply[0x12] = 0
        if call.count >= messageOffset { put32(reply, 0x1c, 0) }
        return call.count
    }

    private static func u16(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt16 {
        UInt16(b[o]) | UInt16(b[o + 1]) << 8
    }
    private static func u32(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt32 {
        o + 4 <= b.count ? UInt32(littleEndian: b.loadUnaligned(fromByteOffset: o, as: UInt32.self)) : 0
    }
    private static func put16(_ b: UnsafeMutableRawBufferPointer, _ o: Int, _ v: UInt16) {
        b[o] = UInt8(truncatingIfNeeded: v); b[o + 1] = UInt8(truncatingIfNeeded: v >> 8)
    }
    private static func put32(_ b: UnsafeMutableRawBufferPointer, _ o: Int, _ v: UInt32) {
        if o + 4 <= b.count { b.storeBytes(of: v.littleEndian, toByteOffset: o, as: UInt32.self) }
    }
}

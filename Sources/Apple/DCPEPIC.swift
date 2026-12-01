// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// EPIC: the message framing Apple's multi-service coprocessor endpoints put
// inside each AFK ring entry. ep 0x2a (dcpdptx-port) carries its service calls
// this way. An AFK entry's payload is an `epic_hdr` (0x10) then one or more
// `epic_sub_hdr` (0x18) sections; the HDMI path uses the *inline* form, where
// a service call's bytes follow the sub-header in the same entry (the other,
// native form points at separate DVA buffers — not needed here).
//
// EPIC inline AP->DCP command framing, reply sub-walk, and
// dcp_afk_answer_call (:849, the firmware->AP call). This is the pure wire
// format — the exact field offsets, the 4-byte retcode slot, inline_len, and
// which sub-header category means what — host-tested. The AFK ring that
// carries the entries, and the loop that pumps them, are the hardware glue on
// top (AFK.send + the dptx endpoint driver).

enum EPIC {
    static let headerSize = 0x10        // epic_hdr
    static let subHeaderSize = 0x18     // epic_sub_hdr

    // epic_sub_hdr.category.
    static let catReport: UInt8 = 0x00
    static let catNotify: UInt8 = 0x10  // an inline service call / notification
    static let catReply: UInt8 = 0x20
    static let catCommand: UInt8 = 0x30
    // epic_sub_hdr.type.
    static let subAnnounce: UInt16 = 0x30
    static let subStdService: UInt16 = 0xc0
    // afk_qe.type.
    static let typeNotify: UInt32 = 0
    static let typeNotifyAck: UInt32 = 8

    // epic_hdr field offsets.
    private static let offHdrVersion = 0
    private static let offHdrSeq = 1
    // epic_sub_hdr field offsets.
    private static let offLength = 0
    private static let offVersion = 4
    private static let offCategory = 5
    private static let offType = 6
    private static let offSeq = 0x10
    private static let offFlags = 0x13
    private static let offInlineLen = 0x14

    private static func put16(_ b: UnsafeMutableRawBufferPointer, _ o: Int, _ v: UInt16) {
        if o + 2 <= b.count { b.storeBytes(of: v.littleEndian, toByteOffset: o, as: UInt16.self) }
    }
    private static func put32(_ b: UnsafeMutableRawBufferPointer, _ o: Int, _ v: UInt32) {
        if o + 4 <= b.count { b.storeBytes(of: v.littleEndian, toByteOffset: o, as: UInt32.self) }
    }
    private static func load16(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt16 {
        o + 2 <= b.count ? UInt16(littleEndian: b.loadUnaligned(fromByteOffset: o, as: UInt16.self)) : 0
    }
    private static func load32(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt32 {
        o + 4 <= b.count ? UInt32(littleEndian: b.loadUnaligned(fromByteOffset: o, as: UInt32.self)) : 0
    }

    /// Build an inline service-command entry payload (dcp_afk_command): the
    /// epic_hdr, a CAT_NOTIFY sub-header of subtype `subtype` (0xc0 for a
    /// standard service call), a zero retcode slot, then `tx`. `cap` is the
    /// reply capacity the firmware is told (inline_len). Returns the payload
    /// length, or 0 if `entry` is too small.
    static func command(into entry: UnsafeMutableRawBufferPointer, seq: UInt16, subSeq: UInt16,
                        subtype: UInt16, tx: UnsafeRawBufferPointer, cap: UInt32) -> Int {
        let total = headerSize + subHeaderSize + 4 + tx.count
        guard entry.count >= total else { return 0 }
        for i in 0..<total { entry[i] = 0 }
        entry[offHdrVersion] = 2
        put16(entry, offHdrSeq, seq)
        let s = headerSize
        put32(entry, s + offLength, UInt32(4 + tx.count))
        entry[s + offVersion] = 4
        entry[s + offCategory] = catNotify
        put16(entry, s + offType, subtype)
        put16(entry, s + offSeq, subSeq)
        put32(entry, s + offInlineLen, cap)
        // retcode slot (4 bytes) stays zero; the body follows it.
        let bodyAt = s + subHeaderSize + 4
        for i in 0..<tx.count { entry[bodyAt + i] = tx[i] }
        return total
    }

    /// What a received entry's first interesting sub-header is. `payload` is
    /// the entry body (after the 16-byte afk_qe), `size` its length.
    enum Section {
        /// A CAT_REPLY to our command: retcode and the reply body (past the
        /// 4-byte retcode).
        case reply(retcode: UInt32, bodyOffset: Int, bodyLength: Int)
        /// A firmware->AP standard service call (CAT_NOTIFY, STD_SERVICE): the
        /// epic_std_call + body, and the sub seq to echo in the ack.
        case serviceCall(callOffset: Int, callLength: Int, subSeq: UInt16)
        /// A notification (category 1, type 0x10/0x11) that just needs an ack.
        case notify(subSeq: UInt16, type: UInt16)
        case none
    }

    /// Walk the sub-headers and return the first actionable one — a reply, a
    /// firmware call, or a notification — skipping the outer epic_hdr.
    static func firstSection(in payload: UnsafeRawBufferPointer, size: Int) -> Section {
        var off = headerSize
        while off + subHeaderSize <= size {
            let length = Int(load32(payload, off + offLength))
            let category = payload[off + offCategory]
            let type = load16(payload, off + offType)
            let sseq = load16(payload, off + offSeq)
            let body = off + subHeaderSize
            guard body + length <= size else { break }
            if (category >> 4) == 1 && (type == 0x10 || type == 0x11) {
                return .notify(subSeq: sseq, type: type)
            }
            if category == catNotify && type == subStdService {
                return .serviceCall(callOffset: body, callLength: length, subSeq: sseq)
            }
            if (category >> 4) == 2 && length >= 4 {
                return .reply(retcode: load32(payload, body),
                              bodyOffset: body + 4, bodyLength: length - 4)
            }
            off = body + length
        }
        return .none
    }

    /// Build the NOTIFY_ACK entry that answers a firmware service call: the
    /// epic_hdr, a CAT_REPLY STD_SERVICE sub-header echoing the call's sub
    /// seq, then the reply the port produced (the 0x44 header + answered
    /// body). `call` is the epic_std_call+body from the entry, `port` fills
    /// the reply. Returns (payload length, PHY action), or nil if malformed.
    static func answerServiceCall(into entry: UnsafeMutableRawBufferPointer, seq: UInt16,
                                  subSeq: UInt16, call: UnsafeRawBufferPointer,
                                  port: DPTXPort) -> (length: Int, action: DPTXAction)? {
        let s = headerSize
        let replyAt = s + subHeaderSize
        guard entry.count > replyAt else { return nil }
        let replyBuf = UnsafeMutableRawBufferPointer(rebasing: entry[replyAt...])
        guard let r = port.serve(payload: call, reply: replyBuf) else { return nil }
        let psize = r.length                      // 0x44 + body, as the oracle's psize
        for i in 0..<replyAt { entry[i] = 0 }
        entry[offHdrVersion] = 2
        put16(entry, offHdrSeq, seq)
        put32(entry, s + offLength, UInt32(psize))
        entry[s + offVersion] = 4
        entry[s + offCategory] = catReply
        put16(entry, s + offType, subStdService)
        put16(entry, s + offSeq, subSeq)
        entry[s + offFlags] = 0x08
        put32(entry, s + offInlineLen, UInt32(psize >= 4 ? psize - 4 : 0))
        return (replyAt + psize, r.action)
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// Pins the EPIC inline wire format: the command entry, the reply sub-walk, and the
/// firmware-call answer (dcp_afk_answer_call :849). These header offsets are
/// invisible to test any other way — a field in the wrong place is a hang on
/// the machine.
final class DCPEPICTests: XCTestCase {
    private func read16(_ b: [UInt8], _ o: Int) -> UInt16 { UInt16(b[o]) | UInt16(b[o + 1]) << 8 }
    private func read32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }

    /// A command entry: epic_hdr (0x10), CAT_NOTIFY/STD_SERVICE sub (0x18),
    /// a zero retcode slot, then the tx bytes.
    func testCommandEntryLayout() {
        var entry = [UInt8](repeating: 0xff, count: 0x100)
        let tx: [UInt8] = [0xaa, 0xbb, 0xcc, 0xdd, 0x11, 0x22]
        let n = tx.withUnsafeBytes { t in
            entry.withUnsafeMutableBytes { e in
                EPIC.command(into: e, seq: 0x1234, subSeq: 0x55, subtype: 0xc0, tx: t, cap: 0x40)
            }
        }
        XCTAssertEqual(n, 0x10 + 0x18 + 4 + tx.count)
        XCTAssertEqual(entry[0], 2)                        // epic_hdr.version
        XCTAssertEqual(read16(entry, 1), 0x1234)           // epic_hdr.seq
        let s = 0x10
        XCTAssertEqual(read32(entry, s + 0), UInt32(4 + tx.count))  // sub.length
        XCTAssertEqual(entry[s + 4], 4)                    // sub.version
        XCTAssertEqual(entry[s + 5], 0x10)                 // sub.category CAT_NOTIFY
        XCTAssertEqual(read16(entry, s + 6), 0xc0)         // sub.type STD_SERVICE
        XCTAssertEqual(read16(entry, s + 0x10), 0x55)      // sub.seq
        XCTAssertEqual(read32(entry, s + 0x14), 0x40)      // sub.inline_len = cap
        XCTAssertEqual(read32(entry, s + 0x18), 0)         // retcode slot
        for i in 0..<tx.count { XCTAssertEqual(entry[s + 0x18 + 4 + i], tx[i]) }
    }

    /// A CAT_REPLY entry is found and its retcode/body extracted past the
    /// 4-byte retcode.
    func testParseReply() {
        var entry = [UInt8](repeating: 0, count: 0x80)
        let s = 0x10
        // sub-header: length = 4 + 8 body, category CAT_REPLY (0x20), type 0xc0
        let bodyLen = 8
        entry[s + 0] = UInt8(4 + bodyLen)                  // length (low byte)
        entry[s + 4] = 4                                   // version
        entry[s + 5] = 0x20                                // CAT_REPLY
        entry[s + 6] = 0xc0
        // retcode 0 at body+0, then 8 bytes of payload
        let body = s + 0x18
        entry[body + 0] = 0                                // retcode
        for i in 0..<bodyLen { entry[body + 4 + i] = UInt8(0x40 + i) }
        entry.withUnsafeBytes {
            switch EPIC.firstSection(in: $0, size: body + 4 + bodyLen) {
            case .reply(let rc, let off, let len):
                XCTAssertEqual(rc, 0)
                XCTAssertEqual(len, bodyLen)
                XCTAssertEqual($0[off], 0x40)
                XCTAssertEqual($0[off + bodyLen - 1], UInt8(0x40 + bodyLen - 1))
            default:
                XCTFail("expected a reply")
            }
        }
    }

    /// A firmware->AP service call (CAT_NOTIFY/STD_SERVICE) is recognised and
    /// its sub seq reported for the ack.
    func testParseServiceCall() {
        var entry = [UInt8](repeating: 0, count: 0x100)
        let s = 0x10
        let callLen = 0x44 + 0x40
        entry[s + 0] = UInt8(truncatingIfNeeded: callLen)
        entry[s + 1] = UInt8(truncatingIfNeeded: callLen >> 8)
        entry[s + 4] = 4
        entry[s + 5] = 0x10                                // CAT_NOTIFY
        entry[s + 6] = 0xc0                                // STD_SERVICE
        entry[s + 0x10] = 0x77                             // sub seq
        entry.withUnsafeBytes {
            switch EPIC.firstSection(in: $0, size: s + 0x18 + callLen) {
            case .serviceCall(let off, let len, let sseq):
                XCTAssertEqual(off, s + 0x18)
                XCTAssertEqual(len, callLen)
                XCTAssertEqual(sseq, 0x77)
            default:
                XCTFail("expected a service call")
            }
        }
    }

    /// End to end: wrap a firmware GetMaxLinkRate call in an entry, answer it,
    /// and check the ack entry carries a CAT_REPLY sub and the 0x1e at the
    /// right place (0x44 header + body+0x10) — the whole dptx reply path.
    func testAnswerServiceCall() {
        // Inbound entry: epic_hdr + CAT_NOTIFY/STD_SERVICE sub + epic_std_call.
        let bodyLen = 0x40
        let callLen = 0x44 + bodyLen
        var inbound = [UInt8](repeating: 0, count: 0x10 + 0x18 + callLen)
        let s = 0x10
        inbound[s + 0] = UInt8(truncatingIfNeeded: callLen)        // sub.length
        inbound[s + 1] = UInt8(truncatingIfNeeded: callLen >> 8)
        inbound[s + 5] = 0x10; inbound[s + 6] = 0xc0
        inbound[s + 0x10] = 0x5a                           // sub seq
        let call = s + 0x18
        // epic_std_call: type @8 = GetMaxLinkRate (7), len @0xc = bodyLen
        inbound[call + 8] = UInt8(DPTX.getMaxLinkRate)
        inbound[call + 0xc] = UInt8(truncatingIfNeeded: bodyLen)

        let port = DPTXPort()
        var ack = [UInt8](repeating: 0, count: 0x200)
        var length = 0
        inbound.withUnsafeBytes { ib in
            ack.withUnsafeMutableBytes { ob in
                guard case let .serviceCall(off, len, sseq) = EPIC.firstSection(in: ib, size: inbound.count) else {
                    return XCTFail("not a service call")
                }
                let callBuf = UnsafeRawBufferPointer(rebasing: ib[off..<off + len])
                guard let r = EPIC.answerServiceCall(into: ob, seq: 1, subSeq: sseq, call: callBuf, port: port) else {
                    return XCTFail("answer nil")
                }
                length = r.length
            }
        }
        // ack entry: CAT_REPLY STD_SERVICE, echoed sub seq, and the reply body.
        XCTAssertEqual(ack[0], 2)                           // epic_hdr.version
        XCTAssertEqual(ack[s + 5], 0x20)                    // CAT_REPLY
        XCTAssertEqual(read16(ack, s + 6), 0xc0)            // STD_SERVICE
        XCTAssertEqual(read16(ack, s + 0x10), 0x5a)         // echoed sub seq
        XCTAssertEqual(read32(ack, s + 0), UInt32(callLen)) // sub.length = psize
        // The reply body starts at 0x10 + 0x18; GetMaxLinkRate value is at the
        // std-call body +0x10, i.e. reply + 0x44 + 0x10.
        let reply = s + 0x18
        XCTAssertEqual(read32(ack, reply + 0x44 + 0x10), 0x1e)
        XCTAssertEqual(length, reply + callLen)
    }
}

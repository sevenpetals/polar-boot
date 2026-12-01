// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// The AArch64 load/store decoder used for the stage-2 MMIO trap fallback
/// (ESR.ISS.ISV == 0). Encodings below are hand-assembled and cross-checked;
/// the decoder is a port of m1n1 src/hv_vm.c emulate_load/emulate_store (integer
/// GPR forms), so these pin the same behaviour the trap replay depends on.
final class InstructionDecodeTests: XCTestCase {

    func testLdrImmUnsigned64() {
        // ldr x1, [x0]
        XCTAssertEqual(DecodedAccess.decode(0xF9400001, isWrite: false),
                       DecodedAccess(kind: .load, bytes: 8, rt: 1))
    }

    func testStrImmUnsigned32() {
        // str w2, [x3]
        XCTAssertEqual(DecodedAccess.decode(0xB9000062, isWrite: true),
                       DecodedAccess(kind: .store, bytes: 4, rt: 2))
    }

    func testLdrbByte() {
        // ldrb w0, [x1]
        XCTAssertEqual(DecodedAccess.decode(0x39400020, isWrite: false),
                       DecodedAccess(kind: .load, bytes: 1, rt: 0))
    }

    func testLdrswSignExtendsTo64() {
        // ldrsw x0, [x1] — 4-byte load, sign-extended, 64-bit destination
        XCTAssertEqual(DecodedAccess.decode(0xB9800020, isWrite: false),
                       DecodedAccess(kind: .load, bytes: 4, rt: 0, signExtend: true, is32: false))
    }

    func testLdpSignedOffset64() {
        // ldp x0, x1, [x2]
        XCTAssertEqual(DecodedAccess.decode(0xA9400440, isWrite: false),
                       DecodedAccess(kind: .load, bytes: 16, rt: 0, rt2: 1, isPair: true))
    }

    func testStpPreIndexWritesBack() {
        // stp x0, x1, [x2, #16]!  (pre-index, base x2 += 16)
        XCTAssertEqual(DecodedAccess.decode(0xA9810440, isWrite: true),
                       DecodedAccess(kind: .store, bytes: 16, rt: 0, rt2: 1, isPair: true,
                                     writebackReg: 2, writebackDelta: 16))
    }

    func testLdrPostIndexWritesBack() {
        // ldr x1, [x0], #8  (post-index, base x0 += 8)
        XCTAssertEqual(DecodedAccess.decode(0xF8408401, isWrite: false),
                       DecodedAccess(kind: .load, bytes: 8, rt: 1, writebackReg: 0, writebackDelta: 8))
    }

    func testLdurUnscaled32() {
        // ldur w0, [x1, #-4]
        XCTAssertEqual(DecodedAccess.decode(0xB85FC020, isWrite: false),
                       DecodedAccess(kind: .load, bytes: 4, rt: 0))
    }

    func testWritebackToSpIsRejected() {
        // stp x29, x30, [sp, #-16]!  — Rn==31: m1n1's CHECK_RN bails (not MMIO).
        XCTAssertNil(DecodedAccess.decode(0xA9BF7BFD, isWrite: true))
    }

    func testSimdLoadNotDecoded() {
        // ldr q0, [x0] — SIMD/FP is never a device-MMIO access: nil, not wrong.
        XCTAssertNil(DecodedAccess.decode(0x3DC00000, isWrite: false))
    }

    func testDirectionComesFromWnR() {
        // The same word is decoded as load vs store by the caller's WnR bit;
        // a store opcode asked to decode as a load should not match a load form.
        XCTAssertNil(DecodedAccess.decode(0xB9000062, isWrite: false))  // str, as load
    }
}

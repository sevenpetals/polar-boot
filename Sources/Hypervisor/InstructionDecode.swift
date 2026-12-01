// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// AArch64 load/store decoder for the stage-2 MMIO trap fallback.
//
// When a traced guest access faults to EL2, ESR_EL2.ISS usually carries a valid
// instruction syndrome (ISV==1) giving the access size and transfer register
// directly. For the forms ARM does not populate ISV for — load/store *pair*,
// pre/post-index writeback, some register-offset and acquire/release variants —
// we must read the faulting instruction word and decode it ourselves.
//
// Ported from m1n1 `src/hv_vm.c` `emulate_load`/`emulate_store`, **integer GPR
// forms only**: device MMIO is never reached through SIMD/FP, DC ZVA, or LD1
// structure loads, so those return nil (the caller reports "not decoded" rather
// than replaying wrongly). Unlike m1n1 we do not compute the effective address —
// the stage-2 fault already delivers it via HPFAR/FAR — so we decode only what
// the replay needs: direction, size, transfer register(s), sign extension, and
// base-register writeback.
//
// Pure: no hardware access, unit-tested on the host (see InstructionDecodeTests).

struct DecodedAccess: Equatable {
    enum Kind: Equatable { case load, store }

    var kind: Kind
    /// Total bytes moved: 1, 2, 4, 8, or 16 (a 64-bit pair = two 8-byte halves).
    var bytes: Int
    /// First transfer register, 0...31 (31 is the zero register, reads as 0).
    var rt: Int
    /// Second transfer register for a load/store pair, else -1.
    var rt2: Int
    /// A load/store pair: `bytes` is the total, each half is `bytes / 2`.
    var isPair: Bool
    /// LDRSx: sign-extend the loaded value to the destination width.
    var signExtend: Bool
    /// With `signExtend`, mask the result to 32 bits (the "W" destination form).
    var is32: Bool
    /// Base register updated by pre/post-index addressing, else -1.
    var writebackReg: Int
    /// Signed amount added to the base register on writeback.
    var writebackDelta: Int64

    init(kind: Kind, bytes: Int, rt: Int, rt2: Int = -1, isPair: Bool = false,
         signExtend: Bool = false, is32: Bool = false,
         writebackReg: Int = -1, writebackDelta: Int64 = 0) {
        self.kind = kind; self.bytes = bytes; self.rt = rt; self.rt2 = rt2
        self.isPair = isPair; self.signExtend = signExtend; self.is32 = is32
        self.writebackReg = writebackReg; self.writebackDelta = writebackDelta
    }

    /// Sign-extend the low `bits` of `v` to a signed 64-bit value.
    private static func ext(_ v: UInt32, _ bits: Int) -> Int64 {
        let shift = UInt32(32 - bits)
        return Int64(Int32(bitPattern: v << shift) >> shift)
    }

    /// Decode a faulting load or store. `isWrite` comes from ESR.ISS.WnR (valid
    /// for a data abort even when ISV==0), so we pick the same instruction set
    /// m1n1's caller does. Returns nil for anything not an integer GPR access.
    static func decode(_ insn: UInt32, isWrite: Bool) -> DecodedAccess? {
        isWrite ? decodeStore(insn) : decodeLoad(insn)
    }

    static func decodeLoad(_ insn: UInt32) -> DecodedAccess? {
        let rt = Int(insn & 0x1f)
        let rn = Int((insn >> 5) & 0x1f)
        let imm9 = ext((insn >> 12) & 0x1ff, 9)
        let imm7 = ext((insn >> 15) & 0x7f, 7)
        let size = Int(insn >> 30)                 // 0=byte 1=half 2=word 3=dword
        let bytes = 1 << size
        let is32 = insn & (1 << 22) != 0           // W (32-bit) signed destination
        let rt2 = Int((insn >> 10) & 0x1f)

        // Order mirrors m1n1 emulate_load; masks are not mutually exclusive, so
        // the first match must win exactly as it does there.
        if insn & 0x3fe00400 == 0x38400400 {       // LDRx (imm) pre/post-index
            if rn == 31 { return nil }             // CHECK_RN
            return DecodedAccess(kind: .load, bytes: bytes, rt: rt,
                                 writebackReg: rn, writebackDelta: imm9)
        } else if insn & 0x3fc00000 == 0x39400000 {   // LDRx (imm) unsigned offset
            return DecodedAccess(kind: .load, bytes: bytes, rt: rt)
        } else if insn & 0x3fa00400 == 0x38800400 {   // LDRSx (imm) pre/post-index
            if rn == 31 { return nil }
            return DecodedAccess(kind: .load, bytes: bytes, rt: rt,
                                 signExtend: true, is32: is32,
                                 writebackReg: rn, writebackDelta: imm9)
        } else if insn & 0x3fa00000 == 0x39800000 {   // LDRSx (imm) unsigned offset
            return DecodedAccess(kind: .load, bytes: bytes, rt: rt,
                                 signExtend: true, is32: is32)
        } else if insn & 0x3fe04c00 == 0x38604800 {   // LDRx (register)
            return DecodedAccess(kind: .load, bytes: bytes, rt: rt)
        } else if insn & 0x3fa04c00 == 0x38a04800 {   // LDRSx (register)
            return DecodedAccess(kind: .load, bytes: bytes, rt: rt,
                                 signExtend: true, is32: is32)
        } else if insn & 0x3fe00c00 == 0x38400000 {   // LDURx (unscaled)
            return DecodedAccess(kind: .load, bytes: bytes, rt: rt)
        } else if insn & 0x3fa00c00 == 0x38a00000 {   // LDURSx (unscaled)
            return DecodedAccess(kind: .load, bytes: bytes, rt: rt,
                                 signExtend: true, is32: is32)
        } else if insn & 0xfec00000 == 0x28400000 {   // LDP (signed offset, 32-bit)
            return DecodedAccess(kind: .load, bytes: 8, rt: rt, rt2: rt2, isPair: true)
        } else if insn & 0xfec00000 == 0xa8400000 {   // LDP (signed offset, 64-bit)
            return DecodedAccess(kind: .load, bytes: 16, rt: rt, rt2: rt2, isPair: true)
        } else if insn & 0xfec00000 == 0xa8c00000 {   // LDP (pre/post-index, 64-bit)
            return DecodedAccess(kind: .load, bytes: 16, rt: rt, rt2: rt2, isPair: true,
                                 writebackReg: rn, writebackDelta: imm7 * 8)
        } else if insn & 0x3ffffc00 == 0x08dffc00 {   // LDAR*
            return DecodedAccess(kind: .load, bytes: bytes, rt: rt)
        }
        return nil
    }

    static func decodeStore(_ insn: UInt32) -> DecodedAccess? {
        let rt = Int(insn & 0x1f)
        let rn = Int((insn >> 5) & 0x1f)
        let imm9 = ext((insn >> 12) & 0x1ff, 9)
        let imm7 = ext((insn >> 15) & 0x7f, 7)
        let size = Int(insn >> 30)
        let bytes = 1 << size
        let rt2 = Int((insn >> 10) & 0x1f)

        // Order mirrors m1n1 emulate_store.
        if insn & 0x3fe00400 == 0x38000400 {          // STRx (imm) pre/post-index
            if rn == 31 { return nil }                // CHECK_RN
            return DecodedAccess(kind: .store, bytes: bytes, rt: rt,
                                 writebackReg: rn, writebackDelta: imm9)
        } else if insn & 0x3fc00000 == 0x39000000 {   // STRx (imm) unsigned offset
            return DecodedAccess(kind: .store, bytes: bytes, rt: rt)
        } else if insn & 0x3fe04c00 == 0x38204800 {   // STRx (register)
            return DecodedAccess(kind: .store, bytes: bytes, rt: rt)
        } else if insn & 0xfec00000 == 0x28000000 {   // STP (signed offset, 32-bit)
            return DecodedAccess(kind: .store, bytes: 8, rt: rt, rt2: rt2, isPair: true)
        } else if insn & 0xfec00000 == 0xa8000000 {   // STP (signed offset, 64-bit)
            return DecodedAccess(kind: .store, bytes: 16, rt: rt, rt2: rt2, isPair: true)
        } else if insn & 0xfec00000 == 0xa8800000 {   // STP (pre/post-index, 64-bit)
            if rn == 31 { return nil }                // CHECK_RN
            return DecodedAccess(kind: .store, bytes: 16, rt: rt, rt2: rt2, isPair: true,
                                 writebackReg: rn, writebackDelta: imm7 * 8)
        } else if insn & 0x3fe00c00 == 0x38000000 {   // STURx (unscaled)
            return DecodedAccess(kind: .store, bytes: bytes, rt: rt)
        } else if insn & 0x3ffffc00 == 0x089ffc00 {   // STL*
            return DecodedAccess(kind: .store, bytes: bytes, rt: rt)
        }
        return nil
    }
}

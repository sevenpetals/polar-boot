// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// XNU boot_args as handed over by iBoot (and qemu-sptm's -M darwin). x0 points
// at it in physical memory. Layout per xnu/pexpert/pexpert/arm64/boot.h.
//
// **Every field is assembled from bytes, and that is not style.** iBoot hands
// this pointer over 4-byte aligned — 0x804738004 on one boot, 0x805bd0004 on
// the next — and we read it with the MMU still off, where all memory is
// Device-nGnRnE and an unaligned access is an alignment fault, not a slow load.
// A single `loadUnaligned(fromByteOffset: 16, as: UInt64.self)` for `physBase`
// was enough to kill the machine before it could print one character:
//
//     ESR = 0x96000021  EC=0x25 ISS=0x21  Data abort (same EL)
//     FAR = 0x0000000804738014          <- x0 + 0x10
//
// m1n1 never hits this because it does not read boot_args in place: `_start_c`
// does `memcpy(&cur_boot_args, boot_args, 1152)` into its own aligned struct
// first — visible in its disassembly as `bl memcpy` with w2 = 0x480 — and
// memcpy is byte-safe. Reading bytes here is the same trick without the copy.
//
// This is the third time this trap has been paid for in this tree; see
// `PayloadScan.imageSize` and the note in doc/hardware.md.

import _Volatile

/// One byte, through a load the optimizer is not allowed to merge.
///
/// Plain `b[0] << 24 | b[1] << 16 | ...` looks byte-wise in the source and is
/// not in the object: LLVM recognises the pattern and emits a single `ldr` plus
/// `rev`, which is exactly the wide unaligned access being avoided. The first
/// attempt at this fix was written that way, shipped, and faulted at precisely
/// the same address — `FAR` equal to x0 — because the machine code had not
/// changed at all. Verify in `llvm-objdump`, not in the source.
@inline(__always)
func volatileByte(_ address: UInt64) -> UInt8 {
    VolatileMappedRegister<UInt8>(unsafeBitPattern: UInt(address)).load()
}

struct BootArgs {
    static let size = 1152
    let base: UnsafeRawPointer

    init?(at address: UInt64) {
        guard address != 0, let p = UnsafeRawPointer(bitPattern: UInt(address)) else { return nil }
        let revision = UInt16(volatileByte(address)) | (UInt16(volatileByte(address &+ 1)) << 8)
        let version = UInt16(volatileByte(address &+ 2)) | (UInt16(volatileByte(address &+ 3)) << 8)
        // Accept anything that is not obviously not boot_args. m1n1 does not
        // refuse a newer revision — `dump_boot_args` prints "Unsupported
        // boot_args revision" and carries straight on — because every revision
        // so far has only appended fields, so the ones read here stay put.
        //
        // Refusing was worse than useless: `Platform.discover` then set nothing
        // at all and the console fell back to its QEMU default, a PL011 at
        // 0x09000000, which on Apple silicon is an MMIO write into nothing.
        guard revision != 0, revision < 16, version != 0, version < 16 else { return nil }
        base = p
    }

    private var address: UInt64 { UInt64(UInt(bitPattern: base)) }
    private func u16(_ off: Int) -> UInt16 {
        UInt16(volatileByte(address &+ UInt64(off)))
            | (UInt16(volatileByte(address &+ UInt64(off) &+ 1)) << 8)
    }
    private func u32(_ off: Int) -> UInt32 {
        var v: UInt32 = 0
        for i in 0..<4 { v |= UInt32(volatileByte(address &+ UInt64(off + i))) << (8 * i) }
        return v
    }
    private func u64(_ off: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(volatileByte(address &+ UInt64(off + i))) << (8 * i) }
        return v
    }

    var revision: UInt16 { u16(0) }
    var version: UInt16 { u16(2) }
    var virtBase: UInt64 { u64(8) }
    var physBase: UInt64 { u64(16) }
    var memSize: UInt64 { u64(24) }
    var topOfKernelData: UInt64 { u64(32) }
    var videoBase: UInt64 { u64(40) }
    /// Bytes per row, not pixels.
    var videoStride: UInt64 { u64(56) }
    var videoWidth: UInt64 { u64(64) }
    var videoHeight: UInt64 { u64(72) }
    /// Low byte is bits per pixel; bit 16 is a HiDPI hint.
    var videoDepth: UInt64 { u64(80) }
    var machineType: UInt32 { u32(88) }
    var deviceTreeVirtual: UInt64 { u64(96) }
    var deviceTreeLength: UInt32 { u32(104) }
    var bootFlags: UInt64 { u64(1136) }
    var memSizeActual: UInt64 { u64(1144) }

    /// iBoot gives the device tree as a kernel virtual address.
    var deviceTreePhysical: UInt64 { deviceTreeVirtual &- virtBase &+ physBase }

    var commandLine: UnsafeBufferPointer<UInt8> {
        let p = base.advanced(by: 108).assumingMemoryBound(to: UInt8.self)
        var n = 0
        while n < 1024 && p[n] != 0 { n += 1 }
        return UnsafeBufferPointer(start: p, count: n)
    }
}

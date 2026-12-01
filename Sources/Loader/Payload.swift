// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// What is appended to the image, in m1n1's format.
//
// m1n1's boot.bin is `cat m1n1.bin payload…` and nothing more: no container, no
// index, no table of contents. Everything after the image is read by walking
// forward from the first byte, deciding what each item is by its magic, and
// asking that item how long it is. `src/payload.c` is the whole specification
// and this is a transcription of it.
//
// Four properties of that format decide how anything is built for it, and three
// of them are silent when got wrong:
//
//   * **A device tree carries its own length** (`fdt_totalsize` at +4, big
//     endian), so it can sit anywhere in the sequence.
//   * **An uncompressed kernel does not.** `load_kernel` is handed size 0 for an
//     in-line payload, and the comment there is blunt about it — "kernel blobs
//     unfortunately do not have an accurate file size header" — so it returns
//     NULL and the scan *ends*. A kernel must therefore be last, and every
//     variable must come before it, or it is simply never seen.
//   * **The terminator is four zero bytes**, which is also what padding looks
//     like. That is a feature: `padimage.py` already zero-fills to image_size,
//     so an image with nothing appended terminates correctly by accident.
//   * **An unknown magic ends the scan too**, rather than being skipped. There
//     is no way to skip something whose length you cannot determine, so a
//     corrupt item silently truncates everything after it. We say so; m1n1 does
//     too, and it is worth reading the line.
//
// Compression is deliberately not here. m1n1 carries tinf and minilzlib for gzip
// and XZ; device trees are small and U-Boot is 700 KB, so an uncompressed
// payload costs a fraction of a second of NVMe read and saves ~14 KB of
// inflater. A compressed item is reported as unsupported rather than skipped —
// skipping is impossible anyway, since the compressed length is inside the
// format we would not be parsing.

/// One item found after the image.
enum Payload {
    /// `name=value`, with the trailing newline already removed. m1n1 knows
    /// `chosen.*`, `chainload=`, `display=`, `mitigations=` and `tso=`.
    case variable(UnsafeRawBufferPointer)
    /// A flattened device tree, exactly `fdt_totalsize` bytes.
    case deviceTree(UnsafeRawBufferPointer)
    /// An AArch64 Linux `Image`. Everything to the end of the region, because
    /// an in-line kernel has no trustworthy length — and the last item, always.
    case kernel(UnsafeRawBufferPointer)
    /// A cpio archive, or one wrapped in m1n1's `m1n1_initramfs` + u32 length.
    case initramfs(UnsafeRawBufferPointer)
}

/// Why a scan stopped. Only `.end` is success.
enum PayloadEnd {
    /// Four zero bytes, an IMG4 (SEPFW appended after m1n1), or the region ran
    /// out. Everything that was there has been reported.
    case end
    /// A kernel was reported and nothing after it can be read.
    case kernel
    /// gzip or XZ. We do not carry an inflater, and the item cannot be skipped
    /// because its length lives inside the compressed stream.
    case compressed
    /// A magic we do not know, at this offset from the start of the region.
    /// Anything after it is unreachable.
    case unknown(Int)
    /// An item claimed a length that runs past the end of the region.
    case truncated(Int)
}

enum PayloadScan {
    /// m1n1's own limits, and the reason a stray `=` in binary data does not
    /// swallow the rest of the region as one enormous variable.
    static let maxVariableName = 64
    static let maxVariableValue = 1024

    /// Every read of the region goes through here, one byte per call, and the
    /// call is not inlinable on purpose. Written as `r[at] | r[at+1] << 8 ...`
    /// the optimizer folds four byte loads into one 32-bit load at the same
    /// address — correct on Normal memory, an alignment fault on the
    /// Device-nGnRnE that the early scan runs on. That is how the J813 died
    /// at the kernel header: a 0x36f1-byte tree left the Image on an odd
    /// address and the magic check at +0x38 became `ldr w` at ...729. A call
    /// boundary is the one thing the optimizer will not merge across.
    @inline(never)
    private static func byte(_ r: UnsafeRawBufferPointer, _ at: Int) -> UInt8 { r[at] }

    /// Walk the appended region, calling `each` per item.
    ///
    /// `region` starts at the first byte after the image — `__image_end`, which
    /// is also the end of the file, because `Tools/padimage.py` zero-fills the
    /// binary up to `image_size`. Returns why it stopped.
    static func walk(_ region: UnsafeRawBufferPointer,
                     _ each: (Payload) -> Void) -> PayloadEnd {
        var at = 0
        while true {
            let left = region.count - at
            if left < 4 { return .end }

            if leU32(region, at) == 0 { return .end }
            // m1n1 appends Apple's SEP firmware after itself; its IMG4 container
            // starts five bytes in. Nothing of ours does this, but a boot.bin
            // read off a machine may.
            if left >= 11, beU32(region, at + 5) == 0x1604_494d,
               byte(region, at + 9) == 0x47, byte(region, at + 10) == 0x34 { return .end }
            if byte(region, at) == 0x1f, byte(region, at + 1) == 0x8b { return .compressed }
            if left >= 6, beU32(region, at) == 0xfd37_7a58,
               byte(region, at + 4) == 0x5a, byte(region, at + 5) == 0x00 { return .compressed }

            // A device tree says how long it is, which is what lets anything
            // follow it.
            if beU32(region, at) == 0xd00d_feed {
                guard left >= 8 else { return .truncated(at) }
                let total = Int(beU32(region, at + 4))
                guard total >= 8, total <= left else { return .truncated(at) }
                each(.deviceTree(slice(region, at, total)))
                at += total
                continue
            }

            // m1n1's signature block: a length at +8, and nothing to do with it.
            if left >= 12, matches(region, at, "m1n1_sig") {
                let size = Int(leU32(region, at + 8))
                guard size >= 12, size <= left else { return .truncated(at) }
                at += size
                continue
            }

            // `m1n1_initramfs` + u32 length, then the cpio itself.
            let initramfsTagLength = 14      // "m1n1_initramfs"
            if left >= initramfsTagLength + 4, matches(region, at, "m1n1_initramfs") {
                let header = initramfsTagLength + 4
                let size = Int(leU32(region, at + initramfsTagLength))
                guard size <= left - header else { return .truncated(at) }
                each(.initramfs(slice(region, at + header, size)))
                at += header + size
                continue
            }

            // A bare cpio, which like a kernel has no length we can trust, so it
            // runs to the end of the region.
            if left >= 5, matches(region, at, "07070") {
                each(.initramfs(slice(region, at, left)))
                return .end
            }

            // The kernel's magic is 0x38 bytes in, not at the start.
            if left >= 0x3c, leU32(region, at + 0x38) == LinuxImageHeader.magic {
                each(.kernel(slice(region, at, left)))
                return .kernel
            }

            if let next = variable(region, at, each) { at = next; continue }

            return .unknown(at)
        }
    }

    /// `name=value\n`. Both bounds are m1n1's, and they are what stops a stray
    /// `=` in a binary blob from being read as a variable that never ends.
    private static func variable(_ region: UnsafeRawBufferPointer, _ at: Int,
                                 _ each: (Payload) -> Void) -> Int? {
        var equals = at
        let nameLimit = min(region.count, at + maxVariableName + 1)
        while equals < nameLimit, byte(region, equals) != 0x3d { // '='
            if byte(region, equals) == 0 { return nil }
            equals += 1
        }
        guard equals < nameLimit, byte(region, equals) == 0x3d else { return nil }

        var newline = equals + 1
        let valueLimit = min(region.count, equals + 1 + maxVariableValue + 1)
        while newline < valueLimit, byte(region, newline) != 0x0a { // '\n'
            newline += 1
        }
        guard newline < valueLimit, byte(region, newline) == 0x0a else { return nil }

        each(.variable(slice(region, at, newline - at)))
        return newline + 1
    }

    /// A `StaticString` rather than an array: an array literal is a heap
    /// allocation, and this runs before there is any reason to make one.
    /// `image_size` out of an AArch64 Image header, a byte at a time.
    ///
    /// `LinuxImageHeader` uses `loadUnaligned`, which is a perfectly good load
    /// once the MMU is on and memory is Normal. This runs before that, when
    /// everything is Device-nGnRnE and an unaligned access is an alignment
    /// fault rather than a slow load — and unaligned is the *normal* case here,
    /// because each item starts wherever the one before it ended. A 0x3d-byte
    /// variable puts whatever follows on an odd address. Bytes are read through
    /// `byte(_:_:)` so the compiler cannot merge them back into one wide load.
    static func imageSize(_ r: UnsafeRawBufferPointer) -> UInt64? {
        guard r.count >= 0x3c, leU32(r, 0x38) == LinuxImageHeader.magic else { return nil }
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(byte(r, 0x10 + i)) << (8 * i) }
        return v
    }

    private static func matches(_ r: UnsafeRawBufferPointer, _ at: Int,
                                _ magic: StaticString) -> Bool {
        magic.withUTF8Buffer { m in
            guard at >= 0, at + m.count <= r.count else { return false }
            for i in 0..<m.count where byte(r, at + i) != m[i] { return false }
            return true
        }
    }

    private static func slice(_ r: UnsafeRawBufferPointer, _ at: Int, _ count: Int)
        -> UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(rebasing: r[at..<(at + count)])
    }

    private static func beU32(_ r: UnsafeRawBufferPointer, _ at: Int) -> UInt32 {
        (UInt32(byte(r, at)) << 24) | (UInt32(byte(r, at + 1)) << 16)
            | (UInt32(byte(r, at + 2)) << 8) | UInt32(byte(r, at + 3))
    }

    private static func leU32(_ r: UnsafeRawBufferPointer, _ at: Int) -> UInt32 {
        UInt32(byte(r, at)) | (UInt32(byte(r, at + 1)) << 8)
            | (UInt32(byte(r, at + 2)) << 16) | (UInt32(byte(r, at + 3)) << 24)
    }
}

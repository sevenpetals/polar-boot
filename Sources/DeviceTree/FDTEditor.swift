// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Set one property on one node, into a caller-supplied buffer: open the tree
// with `FDTBuilder`, make the edit, pack it back.
//
// This is the shape the loader and its composers were written against — one
// call, one property, a fresh blob each time — and it is kept while they move
// over to the builder, so the tests that pin down the old engine's behaviour
// go on pinning down the new one. The encoders below have no shim about them
// and are used everywhere.

enum FDTEditor {
    static let headerSize = 40

    /// Kept as a name: the callers and their tests spell it `FDTEditor.Target`.
    typealias Target = FDTBuilder.Target

    static func rebuild(_ fdt: FDT, into out: UnsafeMutableRawPointer, capacity: Int,
                        nodePath: UnsafeBufferPointer<UInt8>, name: UnsafeBufferPointer<UInt8>,
                        value: UnsafeBufferPointer<UInt8>,
                        reserve: (UInt64, UInt64)? = nil) -> Int? {
        rebuild(fdt, into: out, capacity: capacity, target: .path(nodePath),
                name: name, value: value, reserve: reserve)
    }

    static func rebuild(_ fdt: FDT, into out: UnsafeMutableRawPointer, capacity: Int,
                        target where: Target, name: UnsafeBufferPointer<UInt8>,
                        value: UnsafeBufferPointer<UInt8>,
                        reserve: (UInt64, UInt64)? = nil) -> Int? {
        guard var builder = FDTBuilder.open(fdt, into: out, capacity: capacity) else { return nil }
        guard let target = builder.node(`where`) else { return nil }
        guard builder.setProperty(target, name, value) else { return nil }
        if let (address, size) = reserve {
            guard builder.addReservation(address, size) else { return nil }
        }
        return builder.finish()
    }

    // Convenience encoders for the values we write.
    static func be64Bytes(_ v: UInt64, into buf: UnsafeMutablePointer<UInt8>) -> UnsafeBufferPointer<UInt8> {
        for k in 0..<8 { buf[k] = UInt8((v >> (56 - 8 * UInt64(k))) & 0xff) }
        return UnsafeBufferPointer(start: buf, count: 8)
    }

    static func be32Bytes(_ v: UInt32, into buf: UnsafeMutablePointer<UInt8>) -> UnsafeBufferPointer<UInt8> {
        for k in 0..<4 { buf[k] = UInt8((v >> (24 - 8 * UInt32(k))) & 0xff) }
        return UnsafeBufferPointer(start: buf, count: 4)
    }

    /// `v` as `cells` 32-bit big-endian cells, the way a `reg` entry wants it.
    /// Returns the bytes written.
    static func cellBytes(_ v: UInt64, cells: Int, into buf: UnsafeMutablePointer<UInt8>) -> Int {
        for k in 0..<(cells * 4) {
            let shift = (cells * 4 - 1 - k) * 8
            buf[k] = shift < 64 ? UInt8((v >> UInt64(shift)) & 0xff) : 0
        }
        return cells * 4
    }

    /// A NUL-terminated string property value. `buf` needs one byte more than
    /// the string.
    static func stringBytes(_ s: StaticString, into buf: UnsafeMutablePointer<UInt8>) -> UnsafeBufferPointer<UInt8> {
        s.withUTF8Buffer { b in
            for i in 0..<b.count { buf[i] = b[i] }
            buf[b.count] = 0
            return UnsafeBufferPointer(start: buf, count: b.count + 1)
        }
    }
}

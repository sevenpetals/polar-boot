// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// A little Apple tree, built in memory.
///
/// The real one is not in the repository — it carries the machine's serial
/// number, its MAC addresses and its Wi-Fi calibration — so the fixups that
/// read the ADT would otherwise only be testable on the desk that has the
/// fixture set. This writes Apple's layout: a node is a property count, a
/// child count, the properties (a 32-byte name, a length, the value padded to
/// four), then the child nodes in the same shape.
final class SyntheticADT {
    private(set) var name: String
    private var properties: [(String, [UInt8])] = []
    private var children: [SyntheticADT] = []

    init(_ name: String) {
        self.name = name
        properties.append(("name", Array(name.utf8) + [0]))
    }

    @discardableResult
    func string(_ name: String, _ value: String, padTo: Int = 0) -> SyntheticADT {
        var value = Array(value.utf8) + [0]
        while value.count < padTo { value.append(0) }        // Apple pads to fixed widths
        return bytes(name, value)
    }

    /// Replaces rather than appends: a node has one property per name, and a
    /// test that sets one twice means the second.
    @discardableResult
    func bytes(_ name: String, _ value: [UInt8]) -> SyntheticADT {
        if let at = properties.firstIndex(where: { $0.0 == name }) {
            properties[at] = (name, value)
        } else {
            properties.append((name, value))
        }
        return self
    }

    /// For "this machine does not have that", which is half of what these
    /// fixups have to cope with.
    @discardableResult
    func remove(_ name: String) -> SyntheticADT {
        properties.removeAll { $0.0 == name }
        return self
    }

    /// Finds or adds: a tree has one child per name, and a test that names the
    /// same one twice means the same one. (Getting this wrong is silent — the
    /// reader finds the first node and the second is never looked at.)
    @discardableResult
    func child(_ name: String) -> SyntheticADT {
        if let existing = children.first(where: { $0.name == name }) { return existing }
        let node = SyntheticADT(name)
        children.append(node)
        return node
    }

    private func encode(into out: inout [UInt8]) {
        func u32(_ v: UInt32) { for i in 0..<4 { out.append(UInt8((v >> (UInt32(i) * 8)) & 0xff)) } }
        u32(UInt32(properties.count))
        u32(UInt32(children.count))
        for (name, value) in properties {
            let field = Array(name.utf8.prefix(31))
            out += field + [UInt8](repeating: 0, count: 32 - field.count)
            u32(UInt32(value.count))
            out += value
            while out.count % 4 != 0 { out.append(0) }
        }
        for child in children { child.encode(into: &out) }
    }

    var encoded: [UInt8] {
        var out: [UInt8] = []
        encode(into: &out)
        return out
    }

    /// The tree, as the readers want it: a base address and a length.
    func withADT<T>(_ body: (ADT) throws -> T) rethrows -> T {
        let image = encoded
        return try image.withUnsafeBufferPointer { buffer in
            let adt = ADT(at: UInt64(UInt(bitPattern: buffer.baseAddress!)), size: buffer.count)!
            return try body(adt)
        }
    }

    /// An ADT with the handful of properties the identity fixups read, spelled
    /// the way this MacBook Air spells them — fixed-width and NUL-padded,
    /// which is the part a reader gets wrong if it trusts the length.
    static func macBookAir() -> SyntheticADT {
        let root = SyntheticADT("device-tree")
        root.string("model", "MacBookAir10,1")
        root.string("manufacturer", "Apple Inc.")
        root.string("serial-number", "C02TEST00001", padTo: 32)
        root.string("target-type", "J313")
        let chosen = root.child("chosen")
        chosen.string("firmware-version", "iBoot-8422.141.2", padTo: 256)
        chosen.string("system-firmware-version", "iBoot-13822.41.1")
        chosen.bytes("random-seed", (0..<64).map { UInt8($0 &+ 1) })
        let ipd = root.child("arm-io").child("spi3").child("ipd")
        ipd.bytes("kblang-calibration", [0x01, 0x05] + [UInt8](repeating: 0, count: 14))
        return root
    }
}

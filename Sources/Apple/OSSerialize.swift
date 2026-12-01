// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Reader for the binary OSSerialize format (header 0x000000d3) the DCP uses
// for its setDCPAVProp dictionaries — TimingElements, ColorElements and the
// rest, which carry the modes a display offers. The AP picks a mode out of
// these (DCPAVMode.swift).
//
// OSSerialize binary property-list reader. Format: a u32 0xd3 header,
// then objects, each a u32 tag {bit31 last-in-collection (ignored on read),
// bits30:24 type, bits23:0 length} aligned to 4 bytes; a NUMBER carries 8
// bytes, a STRING/SYMBOL/DATA its `length` bytes, a BOOL its value in
// `length`, a DICT/ARRAY/SET its element count (a dict is key, value, key,
// value …), and type 0x0c is a reference to the object at that parse index —
// xnu's OSUnserializeBinary back-reference, a shallow copy.
//
// Pure: the blob is read in place and the node tree is plain indices, so the
// host tests drive it against hand-built blobs. The blob must outlive the
// reader. This runs at DCP-bring-up time, long after the slab heap is up, so
// the Array growth and the bounded recursion here are fine.

final class OSSerialize {
    struct Node {
        var type: UInt8
        var len: UInt32         // count / bits / bytes / bool value
        var num: UInt64
        var dataOffset: Int     // STRING/SYMBOL/DATA bytes, into the blob
        var dataLen: Int
        var first: Int          // first child (dict: key, value, key …)
        var next: Int           // next sibling, -1 for none
    }

    static let dict: UInt8 = 0x01
    static let array: UInt8 = 0x02
    static let set: UInt8 = 0x03
    static let number: UInt8 = 0x04
    static let symbol: UInt8 = 0x08
    static let string: UInt8 = 0x09
    static let data: UInt8 = 0x0a
    static let bool: UInt8 = 0x0b
    private static let object: UInt8 = 0x0c     // a back-reference
    private static let signature: UInt32 = 0x0000_00d3
    private static let maxDepth = 32

    private(set) var nodes: [Node] = []
    private let blob: UnsafeRawBufferPointer
    private var objs: [Int] = []                // parse index -> node

    private init(blob: UnsafeRawBufferPointer) { self.blob = blob }

    /// Parse a blob; nil on any malformed input. The blob's memory must stay
    /// valid for as long as the reader (and its node data offsets) is used.
    static func parse(_ blob: UnsafeRawBufferPointer) -> OSSerialize? {
        guard blob.count >= 8,
              UInt32(littleEndian: blob.loadUnaligned(fromByteOffset: 0, as: UInt32.self)) == signature
        else { return nil }
        let o = OSSerialize(blob: blob)
        var pos = 4
        guard o.parseObject(&pos, depth: 0) != nil else { return nil }
        o.objs = []
        return o
    }

    private func le32(_ o: Int) -> UInt32 {
        UInt32(littleEndian: blob.loadUnaligned(fromByteOffset: o, as: UInt32.self))
    }
    private func le64(_ o: Int) -> UInt64 {
        UInt64(littleEndian: blob.loadUnaligned(fromByteOffset: o, as: UInt64.self))
    }

    /// o->n may move as the array grows; everything here indexes, never holds
    /// a pointer, exactly as the C does.
    private func parseObject(_ pos: inout Int, depth: Int) -> Int? {
        guard depth <= OSSerialize.maxDepth else { return nil }
        pos = (pos + 3) & ~3
        guard pos + 4 <= blob.count else { return nil }
        let tag = le32(pos); pos += 4
        let type = UInt8((tag >> 24) & 0x7f)
        let len = tag & 0xff_ffff

        if type == OSSerialize.object {
            guard Int(len) < objs.count else { return nil }
            var copy = nodes[objs[Int(len)]]
            copy.next = -1
            nodes.append(copy)
            return nodes.count - 1
        }

        let idx = nodes.count
        nodes.append(Node(type: type, len: len, num: 0, dataOffset: 0, dataLen: 0, first: -1, next: -1))
        objs.append(idx)

        switch type {
        case OSSerialize.dict, OSSerialize.array, OSSerialize.set:
            let count = type == OSSerialize.dict ? 2 * len : len
            var prev = -1
            var i: UInt32 = 0
            while i < count {
                guard let child = parseObject(&pos, depth: depth + 1) else { return nil }
                if prev < 0 { nodes[idx].first = child } else { nodes[prev].next = child }
                prev = child
                i += 1
            }
        case OSSerialize.number:
            guard pos + 8 <= blob.count else { return nil }
            nodes[idx].num = le64(pos); pos += 8
        case OSSerialize.symbol, OSSerialize.string, OSSerialize.data:
            guard pos + Int(len) <= blob.count else { return nil }
            nodes[idx].dataOffset = pos; nodes[idx].dataLen = Int(len); pos += Int(len)
        case OSSerialize.bool:
            nodes[idx].num = len != 0 ? 1 : 0
        default:
            return nil
        }
        return idx
    }

    // MARK: - reading the tree

    /// The root node (0), or -1 for an empty tree.
    var root: Int { nodes.isEmpty ? -1 : 0 }

    func type(_ node: Int) -> UInt8 { node < 0 ? 0 : nodes[node].type }

    /// The numeric value of a NUMBER or BOOL node; 0 otherwise.
    func num(_ node: Int) -> UInt64 {
        guard node >= 0 else { return 0 }
        let t = nodes[node].type
        return t == OSSerialize.number || t == OSSerialize.bool ? nodes[node].num : 0
    }

    /// First / next child, for walking an array or a dict's pairs.
    func first(_ node: Int) -> Int { node < 0 ? -1 : nodes[node].first }
    func next(_ node: Int) -> Int { node < 0 ? -1 : nodes[node].next }

    private func keyIs(_ k: Int, _ key: StaticString) -> Bool {
        let t = nodes[k].type
        guard t == OSSerialize.string || t == OSSerialize.symbol else { return false }
        var l = nodes[k].dataLen
        // Symbols count the trailing NUL; strings do not.
        if l > 0 && blob[nodes[k].dataOffset + l - 1] == 0 { l -= 1 }
        guard l == key.utf8CodeUnitCount else { return false }
        var ok = true
        key.withUTF8Buffer { s in
            for i in 0..<l where blob[nodes[k].dataOffset + i] != s[i] { ok = false; break }
        }
        return ok
    }

    /// The value for `key` in a dict, or -1. Mirrors the C walk: key node,
    /// its `next` is the value, and the value's `next` is the next key.
    func get(_ dict: Int, _ key: StaticString) -> Int {
        guard dict >= 0, nodes[dict].type == OSSerialize.dict else { return -1 }
        var k = nodes[dict].first
        while k >= 0 && nodes[k].next >= 0 {
            if keyIs(k, key) { return nodes[k].next }
            k = nodes[nodes[k].next].next
        }
        return -1
    }

    /// Convenience: the number at dict[key].
    func num(_ dict: Int, _ key: StaticString) -> UInt64 { num(get(dict, key)) }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Apple Device Tree (the format iBoot hands to the kernel, m1n1 calls it ADT).
//   node: u32 nProperties, u32 nChildren, then properties, then child nodes
//   property: char name[32], u32 length (bit 31 = placeholder), value padded to 4
// Heap-free reader: find nodes by "a/b/c" path, read properties.

import _Volatile

/// 32-bit load the optimizer cannot widen or merge: with the MMU off the tree
/// is Device memory and anything wider than its 4-byte alignment faults.
@inline(__always) func load32(_ p: UnsafeRawPointer, _ offset: Int) -> UInt32 {
    VolatileMappedRegister<UInt32>(unsafeBitPattern: UInt(bitPattern: p) + UInt(offset)).load()
}

struct ADTProperty {
    let data: UnsafeRawPointer
    let length: Int

    var u32: UInt32? { length >= 4 ? load32(data, 0) : nil }
    func u32(at index: Int) -> UInt32? { index * 4 + 4 <= length ? load32(data, index * 4) : nil }
    // Property values are only 4-byte aligned and we may be reading them with
    // the MMU off (Device memory, alignment-checked), so assemble 64-bit
    // values from two 32-bit loads.
    var u64: UInt64? { u64(at: 0) }
    func u64(at index: Int) -> UInt64? {
        guard index * 8 + 8 <= length else { return nil }
        let lo = load32(data, index * 8)
        let hi = load32(data, index * 8 + 4)
        return UInt64(hi) << 32 | UInt64(lo)
    }
    var bytes: UnsafeBufferPointer<UInt8> {
        UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: length)
    }
    var string: UnsafeBufferPointer<UInt8> {
        let b = bytes
        var n = 0
        while n < b.count && b[n] != 0 { n += 1 }
        return UnsafeBufferPointer(rebasing: b[0..<n])
    }

    /// Is `s` one of the NUL-separated strings (a compatible list)?
    func containsString(_ s: StaticString) -> Bool {
        let b = bytes
        var start = 0
        while start < b.count {
            var end = start
            while end < b.count && b[end] != 0 { end += 1 }
            if FDT.equals(UnsafeBufferPointer(rebasing: b[start..<end]), s) { return true }
            start = end + 1
        }
        return false
    }
}

struct ADT {
    typealias Node = Int          // byte offset of a node header from `base`
    let base: UnsafeRawPointer
    let size: Int

    init?(at address: UInt64, size: Int) {
        guard address != 0, size >= 8, let p = UnsafeRawPointer(bitPattern: UInt(address)) else { return nil }
        base = p
        self.size = size
        // sanity: the root has a "name" property and a plausible child count
        guard property(0, "name") != nil else { return nil }
    }

    /// Nothing in an ADT is bounds-checked by the format: a property length or
    /// a child count that is wrong — or a node that simply is not there, so the
    /// walk keeps going — runs straight off the end. On the machine that reads
    /// whatever is next in RAM and hands back a plausible lie; on a host, where
    /// the tree is exactly as long as the file it came from, it is a fault.
    ///
    /// So every read goes through here, and a read outside the tree reads zero.
    /// That makes counts zero and lengths zero, which makes every walk below
    /// stop instead of wandering.
    private func u32(_ off: Int) -> UInt32 {
        guard off >= 0, off + 4 <= size else { return 0 }
        return load32(base, off)
    }

    /// Is there a node header at `off` at all?
    private func inside(_ off: Int, _ need: Int = 8) -> Bool { off >= 0 && off + need <= size }

    var root: Node { 0 }
    func propertyCount(_ n: Node) -> Int { Int(u32(n)) }
    func childCount(_ n: Node) -> Int { Int(u32(n + 4)) }

    /// Byte size of the subtree at `n` (walks it). Never reports past the end
    /// of the tree, so a caller stepping by this always terminates.
    private func nodeSize(_ n: Node) -> Int {
        guard inside(n) else { return 0 }
        var off = n + 8
        for _ in 0..<propertyCount(n) {
            guard inside(off, 36) else { return size - n }
            let len = Int(u32(off + 32) & 0x7fff_ffff)
            off += 36 + ((len + 3) & ~3)
        }
        for _ in 0..<childCount(n) {
            guard inside(off) else { break }
            let step = nodeSize(off)
            guard step > 0 else { break }
            off += step
        }
        return min(off, size) - n
    }

    private func propName(_ off: Int) -> UnsafeBufferPointer<UInt8> {
        guard inside(off, 32) else { return UnsafeBufferPointer(start: nil, count: 0) }
        let p = base.advanced(by: off).assumingMemoryBound(to: UInt8.self)
        var n = 0
        while n < 32 && p[n] != 0 { n += 1 }
        return UnsafeBufferPointer(start: p, count: n)
    }

    func property(_ n: Node, name: UnsafeBufferPointer<UInt8>) -> ADTProperty? {
        guard inside(n) else { return nil }
        var off = n + 8
        for _ in 0..<propertyCount(n) {
            guard inside(off, 36) else { return nil }
            let len = Int(u32(off + 32) & 0x7fff_ffff)
            if FDT.equals(propName(off), name) {
                guard inside(off + 36, len) else { return nil }
                return ADTProperty(data: base.advanced(by: off + 36), length: len)
            }
            off += 36 + ((len + 3) & ~3)
        }
        return nil
    }

    func property(_ n: Node, _ name: StaticString) -> ADTProperty? {
        name.withUTF8Buffer { property(n, name: $0) }
    }

    /// Offset of the first child node.
    private func firstChild(_ n: Node) -> Int {
        guard inside(n) else { return size }
        var off = n + 8
        for _ in 0..<propertyCount(n) {
            guard inside(off, 36) else { return size }
            let len = Int(u32(off + 32) & 0x7fff_ffff)
            off += 36 + ((len + 3) & ~3)
        }
        return off
    }

    func child(_ n: Node, named name: UnsafeBufferPointer<UInt8>) -> Node? {
        var off = firstChild(n)
        for _ in 0..<childCount(n) {
            guard inside(off) else { return nil }
            if let nm = property(off, "name"), FDT.equals(nm.string, name) { return off }
            let step = nodeSize(off)
            guard step > 0 else { return nil }
            off += step
        }
        return nil
    }

    /// Every property of a node: the name as the tree spells it, and the
    /// value. The port needs this — a fixup that copies `tunable-*` or
    /// `segment-ranges` across cannot name in advance what it will find.
    func forEachProperty(_ n: Node, _ body: (UnsafeBufferPointer<UInt8>, ADTProperty) -> Bool) {
        var off = n + 8
        for _ in 0..<propertyCount(n) {
            let len = Int(u32(off + 32) & 0x7fff_ffff)
            if !body(propName(off), ADTProperty(data: base.advanced(by: off + 36), length: len)) { return }
            off += 36 + ((len + 3) & ~3)
        }
    }

    /// A node's name. In an ADT it is a property, not a header field.
    func name(of n: Node) -> UnsafeBufferPointer<UInt8> {
        property(n, "name")?.string ?? UnsafeBufferPointer(start: nil, count: 0)
    }

    /// Every node, with its parent (nil for the root), depth first. Return
    /// false to stop. Depth is capped at 16, four deeper than Apple's tree.
    func forEachNode(_ body: (Node, Node?) -> Bool) {
        var stack = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var remaining = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &stack) { parents in
            withUnsafeMutableBytes(of: &remaining) { counts in
                let parent = parents.baseAddress!.assumingMemoryBound(to: Int.self)
                let left = counts.baseAddress!.assumingMemoryBound(to: Int.self)
                var depth = 0
                var node = root
                if !body(node, nil) { return }
                parent[0] = node
                left[0] = childCount(node)
                var next = firstChild(node)
                depth = 1
                while depth > 0 {
                    if left[depth - 1] == 0 {
                        depth -= 1
                        if depth > 0 { next = parent[depth] + nodeSize(parent[depth]) }
                        continue
                    }
                    let current = next
                    left[depth - 1] -= 1
                    if !body(current, parent[depth - 1]) { return }
                    if depth < 16 && childCount(current) > 0 {
                        parent[depth] = current
                        left[depth] = childCount(current)
                        next = firstChild(current)
                        depth += 1
                    } else {
                        next = current + nodeSize(current)
                    }
                }
            }
        }
    }

    /// The node above this one, nil for the root.
    func parent(of target: Node) -> Node? {
        var found: Node? = nil
        forEachNode { node, parent in
            if node == target { found = parent; return false }
            return true
        }
        return found
    }

    /// `#address-cells` / `#size-cells`, with Apple's defaults. Apple's own
    /// buses are 2/2 and `reg` is read as u64 pairs almost everywhere, but
    /// the property is there when a bus disagrees.
    func cells(of n: Node) -> (address: Int, size: Int) {
        let a = property(n, "#address-cells")?.u32 ?? 2
        let s = property(n, "#size-cells")?.u32 ?? 2
        return (Int(a), Int(s))
    }

    func forEachChild(_ n: Node, _ body: (Node) -> Bool) {
        var off = firstChild(n)
        for _ in 0..<childCount(n) {
            if !body(off) { return }
            off += nodeSize(off)
        }
    }

    /// Depth-first search for the node carrying a phandle, along with the
    /// node above it. Device trees point at each other this way: `sio` names
    /// its IOMMU by phandle, and what it points at is a mapper node whose
    /// parent is the DART and whose `reg` is the stream.
    func nodeAndParent(withPhandle phandle: UInt32) -> (node: Node, parent: Node?)? {
        search(root, nil, phandle)
    }

    private func search(_ n: Node, _ parent: Node?, _ phandle: UInt32) -> (Node, Node?)? {
        if let p = property(n, "AAPL,phandle"), p.u32 == phandle { return (n, parent) }
        var off = firstChild(n)
        for _ in 0..<childCount(n) {
            if let found = search(off, n, phandle) { return found }
            off += nodeSize(off)
        }
        return nil
    }

    /// "arm-io/uart0" style paths (no leading slash needed).
    func node(atPath path: UnsafeBufferPointer<UInt8>) -> Node? {
        var node = root
        var i = 0
        if path.count > 0 && path[0] == UInt8(ascii: "/") { i = 1 }
        while i < path.count {
            var j = i
            while j < path.count && path[j] != UInt8(ascii: "/") { j += 1 }
            if j > i {
                guard let c = child(node, named: UnsafeBufferPointer(rebasing: path[i..<j])) else { return nil }
                node = c
            }
            i = j + 1
        }
        return node
    }

    func node(atPath path: StaticString) -> Node? {
        path.withUTF8Buffer { node(atPath: $0) }
    }

    /// `reg` entry `index` as (base, length); Apple uses u64 pairs.
    func reg(_ n: Node, index: Int = 0) -> (UInt64, UInt64)? {
        guard let r = property(n, "reg"), let b = r.u64(at: index * 2), let l = r.u64(at: index * 2 + 1) else { return nil }
        return (b, l)
    }

    /// Map a child-bus address through a node's `ranges`. arm-io has several
    /// windows, and only the first one starts at zero: taking the first
    /// parent base for everything puts most devices at the wrong address.
    func resolve(_ childAddress: UInt64, through node: Node) -> UInt64 {
        guard let r = property(node, "ranges") else { return childAddress }
        var i = 0
        while let child = r.u64(at: i * 3), let parent = r.u64(at: i * 3 + 1), let size = r.u64(at: i * 3 + 2) {
            if size > 0, childAddress >= child, childAddress - child < size {
                return parent &+ (childAddress &- child)
            }
            i += 1
        }
        return childAddress
    }

    func rangeCount(_ node: Node) -> Int {
        guard let r = property(node, "ranges") else { return 0 }
        return r.length / 24
    }

    /// `ranges` triplet `index` as (childBase, parentBase, size).
    func ranges(_ n: Node, index: Int = 0) -> (UInt64, UInt64, UInt64)? {
        guard let r = property(n, "ranges"), let c = r.u64(at: index * 3), let p = r.u64(at: index * 3 + 1),
              let s = r.u64(at: index * 3 + 2) else { return nil }
        return (c, p, s)
    }
}

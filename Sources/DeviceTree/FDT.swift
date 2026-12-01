// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Flattened device tree reader (no heap, big-endian, DTB v17 layout).
// Enough to find nodes by path or alias and read reg / compatible /
// stdout-path / memory ranges; not a general-purpose libfdt.

struct FDTProperty {
    let data: UnsafeRawPointer
    let length: Int

    var u32: UInt32? { length >= 4 ? data.loadUnaligned(as: UInt32.self).byteSwapped : nil }
    func u32(at index: Int) -> UInt32? {
        index * 4 + 4 <= length ? data.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self).byteSwapped : nil
    }
    /// Read `cells` 32-bit cells starting at cell `index` as one value.
    func cells(_ cells: Int, at index: Int) -> UInt64? {
        var v: UInt64 = 0
        for i in 0..<cells { guard let c = u32(at: index + i) else { return nil }; v = v << 32 | UInt64(c) }
        return v
    }
    var bytes: UnsafeBufferPointer<UInt8> {
        UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: length)
    }
    /// First NUL-terminated string.
    var string: UnsafeBufferPointer<UInt8> {
        let b = bytes
        var n = 0
        while n < b.count && b[n] != 0 { n += 1 }
        return UnsafeBufferPointer(rebasing: b[0..<n])
    }
    /// Is `s` one of the NUL-separated strings (e.g. a compatible list)?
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

struct FDT {
    static let magic: UInt32 = 0xd00d_feed
    static let tokenBeginNode: UInt32 = 1, tokenEndNode: UInt32 = 2, tokenProp: UInt32 = 3
    static let tokenNop: UInt32 = 4, tokenEnd: UInt32 = 9

    let base: UnsafeRawPointer
    let totalSize: Int
    let structOffset: Int
    let stringsOffset: Int
    let memRsvOffset: Int
    let structSize: Int
    let stringsSize: Int

    init?(at address: UInt64) {
        guard address != 0, let p = UnsafeRawPointer(bitPattern: UInt(address)) else { return nil }
        guard p.loadUnaligned(as: UInt32.self).byteSwapped == Self.magic else { return nil }
        base = p
        totalSize = Int(p.loadUnaligned(fromByteOffset: 4, as: UInt32.self).byteSwapped)
        structOffset = Int(p.loadUnaligned(fromByteOffset: 8, as: UInt32.self).byteSwapped)
        stringsOffset = Int(p.loadUnaligned(fromByteOffset: 12, as: UInt32.self).byteSwapped)
        memRsvOffset = Int(p.loadUnaligned(fromByteOffset: 16, as: UInt32.self).byteSwapped)
        let version = p.loadUnaligned(fromByteOffset: 20, as: UInt32.self).byteSwapped
        structSize = version >= 17 ? Int(p.loadUnaligned(fromByteOffset: 36, as: UInt32.self).byteSwapped)
                                   : totalSize - structOffset
        stringsSize = version >= 17 ? Int(p.loadUnaligned(fromByteOffset: 32, as: UInt32.self).byteSwapped)
                                    : totalSize - stringsOffset
        guard structOffset + structSize <= totalSize, stringsOffset <= totalSize else { return nil }
    }

    private func be32(_ off: Int) -> UInt32 { base.loadUnaligned(fromByteOffset: off, as: UInt32.self).byteSwapped }
    private func be64(_ off: Int) -> UInt64 { base.loadUnaligned(fromByteOffset: off, as: UInt64.self).byteSwapped }

    // MARK: - memory reservation block

    /// Iterate /memreserve/ entries: (address, size), terminated by (0, 0).
    func forEachReservation(_ body: (UInt64, UInt64) -> Void) {
        var off = memRsvOffset
        while off + 16 <= totalSize {
            let a = be64(off), s = be64(off + 8)
            if a == 0 && s == 0 { return }
            body(a, s)
            off += 16
        }
    }

    // MARK: - structure walking

    /// A node is identified by the offset of its BEGIN_NODE token.
    typealias Node = Int
    var root: Node { structOffset }

    private func cString(at off: Int) -> UnsafeBufferPointer<UInt8> {
        let p = base.advanced(by: off).assumingMemoryBound(to: UInt8.self)
        var n = 0
        while off + n < totalSize && p[n] != 0 { n += 1 }
        return UnsafeBufferPointer(start: p, count: n)
    }

    private func nodeName(_ node: Node) -> UnsafeBufferPointer<UInt8> { cString(at: node + 4) }

    /// Offset of the first token after a node's name.
    private func firstToken(after node: Node) -> Int {
        let name = nodeName(node)
        return (node + 4 + name.count + 1 + 3) & ~3
    }

    /// Visit direct children and properties of `node`.
    /// `onProp(nameOffset, prop)` / `onChild(node)`; return false to stop.
    private func scan(_ node: Node, onProp: (UnsafeBufferPointer<UInt8>, FDTProperty) -> Bool,
                      onChild: (Node) -> Bool) {
        var off = firstToken(after: node)
        var depth = 0
        let end = structOffset + structSize
        while off + 4 <= end {
            let tok = be32(off)
            switch tok {
            case Self.tokenBeginNode:
                if depth == 0 { if !onChild(off) { return } }
                depth += 1
                off = firstToken(after: off)
            case Self.tokenEndNode:
                if depth == 0 { return }
                depth -= 1
                off += 4
            case Self.tokenProp:
                let len = Int(be32(off + 4)), nameOff = Int(be32(off + 8))
                if depth == 0 {
                    let prop = FDTProperty(data: base.advanced(by: off + 12), length: len)
                    if !onProp(cString(at: stringsOffset + nameOff), prop) { return }
                }
                off = (off + 12 + len + 3) & ~3
            case Self.tokenNop:
                off += 4
            default:
                return          // END or garbage
            }
        }
    }

    func property(_ node: Node, _ name: StaticString) -> FDTProperty? {
        var found: FDTProperty? = nil
        scan(node, onProp: { n, p in
            if Self.equals(n, name) { found = p; return false }
            return true
        }, onChild: { _ in true })
        return found
    }

    /// Child whose full name ("name@unit") or bare name matches.
    func child(_ node: Node, named name: UnsafeBufferPointer<UInt8>) -> Node? {
        var found: Node? = nil
        scan(node, onProp: { _, _ in true }, onChild: { c in
            let n = nodeName(c)
            if Self.equals(n, name) { found = c; return false }
            // "serial0" matches "serial0@..." only when the request has no unit address
            if !name.contains(UInt8(ascii: "@")), let at = n.firstIndex(of: UInt8(ascii: "@")),
               Self.equals(UnsafeBufferPointer(rebasing: n[0..<at]), name) { found = c; return false }
            return true
        })
        return found
    }

    /// Every node, with its parent (nil for the root), in tree order.
    /// Return false to stop. Depth is capped at 16, which is four more than
    /// any tree we have seen.
    func forEachNode(_ body: (Node, Node?) -> Bool) {
        var stack = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &stack) { raw in
            let parents = raw.baseAddress!.assumingMemoryBound(to: Int.self)
            var depth = 0
            var off = structOffset
            let end = structOffset + structSize
            while off + 4 <= end {
                switch be32(off) {
                case Self.tokenBeginNode:
                    if !body(off, depth > 0 && depth <= 16 ? parents[depth - 1] : nil) { return }
                    if depth < 16 { parents[depth] = off }
                    depth += 1
                    off = firstToken(after: off)
                case Self.tokenEndNode:
                    depth -= 1
                    off += 4
                case Self.tokenProp:
                    off = (off + 12 + Int(be32(off + 4)) + 3) & ~3
                case Self.tokenNop:
                    off += 4
                default:
                    return
                }
            }
        }
    }

    /// The node a phandle points at — how `power-domains` and friends refer
    /// to each other.
    func node(phandle: UInt32) -> Node? {
        var found: Node? = nil
        forEachNode { node, _ in
            if let p = property(node, "phandle")?.u32 ?? property(node, "linux,phandle")?.u32, p == phandle {
                found = node
                return false
            }
            return true
        }
        return found
    }

    /// A node's parent, nil for the root.
    func parent(of target: Node) -> Node? {
        var found: Node? = nil
        forEachNode { node, parent in
            if node == target { found = parent; return false }
            return true
        }
        return found
    }

    /// First node whose `compatible` lists `s`, searched among the root's
    /// children and one level below them (a /soc or /bus), with its parent.
    /// Enough for the flat trees a loader hands a payload; not a full walk.
    func node(compatible s: StaticString) -> (node: Node, parent: Node)? {
        var found: Node? = nil
        var parent: Node = root
        forEachChild(root) { child in
            if let c = property(child, "compatible"), c.containsString(s) {
                found = child; parent = root; return false
            }
            forEachChild(child) { grandchild in
                if let c = property(grandchild, "compatible"), c.containsString(s) {
                    found = grandchild; parent = child; return false
                }
                return true
            }
            return found == nil
        }
        guard let node = found else { return nil }
        return (node, parent)
    }

    /// First child (depth-first, direct children only) with a given device_type.
    func child(_ node: Node, deviceType: StaticString) -> Node? {
        var found: Node? = nil
        scan(node, onProp: { _, _ in true }, onChild: { c in
            if let t = property(c, "device_type"), Self.equals(t.string, deviceType) { found = c; return false }
            return true
        })
        return found
    }

    func forEachChild(_ node: Node, _ body: (Node) -> Bool) {
        scan(node, onProp: { _, _ in true }, onChild: body)
    }

    /// Visit a node's own properties: `body(name, value)`, false to stop.
    func forEachProperty(_ node: Node, _ body: (UnsafeBufferPointer<UInt8>, FDTProperty) -> Bool) {
        scan(node, onProp: body, onChild: { _ in true })
    }

    /// A node's name as the tree spells it ("soc" or "framebuffer@9e262c000";
    /// empty for the root).
    func name(of node: Node) -> UnsafeBufferPointer<UInt8> { nodeName(node) }

    /// Resolve "/a/b@1/c" or an alias ("serial0"). Ignores anything after ':'.
    func node(atPath path: UnsafeBufferPointer<UInt8>) -> Node? {
        nodeWithParent(atPath: path)?.node
    }

    /// Same, also returning the parent (nil for the root). No recursion
    /// except through alias targets, and no captured state: Embedded Swift
    /// would otherwise heap-box it, and there is no heap.
    func nodeWithParent(atPath path: UnsafeBufferPointer<UInt8>) -> (node: Node, parent: Node?)? {
        var end = path.count
        if let colon = path.firstIndex(of: UInt8(ascii: ":")) { end = colon }
        let p = UnsafeBufferPointer(rebasing: path[0..<end])
        if p.count == 0 { return nil }
        if p[0] != UInt8(ascii: "/") {
            guard let aliases = child(root, named: Self.buf("aliases")),
                  let target = property(aliases, name: p) else { return nil }
            return nodeWithParent(atPath: target.string)
        }
        var node = root
        var parent: Node? = nil
        var i = 1
        while i < p.count {
            var j = i
            while j < p.count && p[j] != UInt8(ascii: "/") { j += 1 }
            if j > i {
                guard let c = child(node, named: UnsafeBufferPointer(rebasing: p[i..<j])) else { return nil }
                parent = node
                node = c
            }
            i = j + 1
        }
        return (node, parent)
    }

    func node(atPath path: StaticString) -> Node? {
        path.withUTF8Buffer { node(atPath: $0) }
    }

    /// Property lookup with a runtime name.
    func property(_ node: Node, name: UnsafeBufferPointer<UInt8>) -> FDTProperty? {
        var found: FDTProperty? = nil
        scan(node, onProp: { n, p in
            if Self.equals(n, name) { found = p; return false }
            return true
        }, onChild: { _ in true })
        return found
    }

    /// #address-cells / #size-cells of `node` (defaults 2/1 per spec).
    func cells(of node: Node) -> (address: Int, size: Int) {
        let a = property(node, "#address-cells")?.u32 ?? 2
        let s = property(node, "#size-cells")?.u32 ?? 1
        return (Int(a), Int(s))
    }

    /// First (address, size) pair of a node's `reg`, using the parent's cells.
    func reg(_ node: Node, parent: Node, index: Int = 0) -> (UInt64, UInt64)? {
        guard let r = property(node, "reg") else { return nil }
        let c = cells(of: parent)
        let stride = c.address + c.size
        guard let a = r.cells(c.address, at: index * stride),
              let s = r.cells(c.size, at: index * stride + c.address) else { return nil }
        return (a, s)
    }

    // MARK: - helpers

    static func equals(_ a: UnsafeBufferPointer<UInt8>, _ s: StaticString) -> Bool {
        s.withUTF8Buffer { equals(a, $0) }
    }
    static func equals(_ a: UnsafeBufferPointer<UInt8>, _ b: UnsafeBufferPointer<UInt8>) -> Bool {
        if a.count != b.count { return false }
        for i in 0..<a.count where a[i] != b[i] { return false }
        return true
    }
    /// StaticString -> buffer for the duration of the current scope only.
    static func buf(_ s: StaticString) -> UnsafeBufferPointer<UInt8> {
        UnsafeBufferPointer(start: s.utf8Start, count: s.utf8CodeUnitCount)
    }
}

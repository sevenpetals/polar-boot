// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// A flattened tree open for editing, in one buffer.
//
// The layout is libfdt's, and the reason is the same: the strings block sits
// immediately after the struct block and moves with it, so a property's name
// offset — which is relative to the strings block — survives every insert.
// Free space is whatever is left at the end.
//
//     [header 40][reservations][struct][strings]  …free…
//
// Two consequences are worth stating because they are what make the port
// mechanical. The header is rewritten after every change, so the tree is a
// valid, canonically packed tree at all times: `view` hands it to the reader
// in `FDT.swift`, and the tests can run `validate()` after every single
// mutation. And a `NodeRef` stays pointing at its node across edits, because
// every splice rewrites the live ones — so a fixup can create a node, take
// its phandle, and go on writing to a node it looked up earlier, which is
// exactly the shape m1n1's carveout code has.

struct FDTBuilder {
    /// Live node references. Three is the most any one fixup has needed;
    /// sixteen leaves room to be careless in a loop, and running out is a
    /// visible nil rather than a silently wrong write.
    static let maxReferences = 16

    private let buffer: UnsafeMutableRawPointer
    private let capacity: Int
    private var structOffset: Int
    private var structSize: Int
    private var stringsSize: Int
    private var references: (Int, Int, Int, Int, Int, Int, Int, Int,
                             Int, Int, Int, Int, Int, Int, Int, Int)
    private var live: UInt16 = 0

    /// A node that survives edits. Dead once its subtree is deleted.
    struct NodeRef: Equatable {
        fileprivate let slot: Int
    }

    /// How a caller names the node it means. A path whose last component is
    /// missing is created; the other two must resolve, because there is no
    /// way to invent a node nothing has a path to.
    enum Target {
        case path(UnsafeBufferPointer<UInt8>)
        case phandle(UInt32)
        case parentOfPhandle(UInt32)
    }

    /// Track a node the caller found through `view`. That offset is good
    /// until the next mutation, which is the whole reason it has to become a
    /// reference before anything is written.
    mutating func nodeAt(_ node: FDT.Node) -> NodeRef? { retain(node) }

    mutating func node(_ target: Target) -> NodeRef? {
        switch target {
        case .phandle(let phandle):
            return node(phandle: phandle)
        case .parentOfPhandle(let phandle):
            guard let node = node(phandle: phandle) else { return nil }
            return parent(of: node)
        case .path(let path):
            if let node = node(atPath: path) { return node }
            var slash = -1
            for i in 0..<path.count where path[i] == UInt8(ascii: "/") { slash = i }
            guard slash >= 0, slash + 1 < path.count else { return nil }
            let parentPath = slash == 0 ? FDT.buf("/") : UnsafeBufferPointer(rebasing: path[0..<slash])
            guard let parent = node(atPath: parentPath) else { return nil }
            return addSubnode(parent, named: UnsafeBufferPointer(rebasing: path[(slash + 1)..<path.count]))
        }
    }

    // MARK: - opening and closing

    /// Copy `fdt` into `buffer` and open it for editing. nil when the buffer
    /// cannot hold the tree.
    static func open(_ fdt: FDT, into buffer: UnsafeMutableRawPointer, capacity: Int) -> FDTBuilder? {
        let source = fdt.base
        // Reservations, up to and including the (0, 0) terminator.
        var reservationBytes = 0
        while fdt.memRsvOffset + reservationBytes + 16 <= fdt.totalSize {
            let a = source.loadUnaligned(fromByteOffset: fdt.memRsvOffset + reservationBytes, as: UInt64.self)
            let s = source.loadUnaligned(fromByteOffset: fdt.memRsvOffset + reservationBytes + 8, as: UInt64.self)
            reservationBytes += 16
            if a == 0 && s == 0 { break }
        }
        let structOffset = FDTBuilder.headerSize + reservationBytes     // 8-aligned by construction
        guard structOffset + fdt.structSize + fdt.stringsSize <= capacity else { return nil }

        buffer.advanced(by: FDTBuilder.headerSize)
              .copyMemory(from: source.advanced(by: fdt.memRsvOffset), byteCount: reservationBytes)
        buffer.advanced(by: structOffset)
              .copyMemory(from: source.advanced(by: fdt.structOffset), byteCount: fdt.structSize)
        buffer.advanced(by: structOffset + fdt.structSize)
              .copyMemory(from: source.advanced(by: fdt.stringsOffset), byteCount: fdt.stringsSize)

        var b = FDTBuilder(buffer: buffer, capacity: capacity, structOffset: structOffset,
                           structSize: fdt.structSize, stringsSize: fdt.stringsSize,
                           references: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        b.put32(28, source.loadUnaligned(fromByteOffset: 28, as: UInt32.self).byteSwapped)  // boot cpuid
        b.writeHeader()
        return b
    }

    /// The tree is already packed; this only says how big it is.
    func finish() -> Int { totalSize }

    /// What the reader sees, mid-edit.
    var view: FDT { FDT(at: UInt64(UInt(bitPattern: buffer)))! }

    var totalSize: Int { structOffset + structSize + stringsSize }
    var freeSpace: Int { capacity - totalSize }

    // MARK: - node identity

    var root: NodeRef {
        mutating get { retain(structOffset)! }
    }

    mutating func node(atPath path: UnsafeBufferPointer<UInt8>) -> NodeRef? {
        guard let node = view.node(atPath: path) else { return nil }
        return retain(node)
    }

    mutating func node(atPath path: StaticString) -> NodeRef? {
        path.withUTF8Buffer { node(atPath: $0) }
    }

    mutating func node(phandle: UInt32) -> NodeRef? {
        guard let node = view.node(phandle: phandle) else { return nil }
        return retain(node)
    }

    mutating func child(_ parent: NodeRef, named name: UnsafeBufferPointer<UInt8>) -> NodeRef? {
        guard let offset = offset(parent), let c = view.child(offset, named: name) else { return nil }
        return retain(c)
    }

    mutating func parent(of node: NodeRef) -> NodeRef? {
        guard let offset = offset(node), let p = view.parent(of: offset) else { return nil }
        return retain(p)
    }

    func isLive(_ node: NodeRef) -> Bool { offset(node) != nil }

    mutating func release(_ node: NodeRef) {
        guard node.slot >= 0, node.slot < Self.maxReferences else { return }
        live &= ~(UInt16(1) << UInt16(node.slot))
    }

    /// Drop every reference. For the top of a loop body, so a fixup that
    /// iterates does not have to remember to release each one.
    mutating func releaseAll() { live = 0 }

    func name(of node: NodeRef) -> UnsafeBufferPointer<UInt8> {
        guard let offset = offset(node) else { return UnsafeBufferPointer(start: nil, count: 0) }
        return view.name(of: offset)
    }

    func property(_ node: NodeRef, _ name: UnsafeBufferPointer<UInt8>) -> FDTProperty? {
        guard let offset = offset(node) else { return nil }
        return view.property(offset, name: name)
    }

    func property(_ node: NodeRef, _ name: StaticString) -> FDTProperty? {
        name.withUTF8Buffer { property(node, $0) }
    }

    // MARK: - properties

    /// Replace the property if the node has one of that name, else add it
    /// ahead of the node's first child — a property after a subnode is
    /// invisible to libfdt.
    mutating func setProperty(_ node: NodeRef, _ name: UnsafeBufferPointer<UInt8>,
                              _ value: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let node = offset(node) else { return false }
        guard let nameOffset = intern(name) else { return false }
        let padded = (value.count + 3) & ~3
        if let existing = findProperty(node, name) {
            let old = 12 + ((Int(be32(existing + 4)) + 3) & ~3)
            guard splice(at: existing, remove: old, insert: 12 + padded) else { return false }
            writeProperty(at: existing, nameOffset: nameOffset, value: value)
        } else {
            let at = insertionPoint(node)
            guard splice(at: at, remove: 0, insert: 12 + padded) else { return false }
            writeProperty(at: at, nameOffset: nameOffset, value: value)
        }
        return true
    }

    /// Extend the property, creating it when absent. This is how
    /// `iommu-addresses` and `memory-region` get built: one triple, one
    /// phandle at a time.
    mutating func appendToProperty(_ node: NodeRef, _ name: UnsafeBufferPointer<UInt8>,
                                   _ value: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let nodeOffset = offset(node) else { return false }
        guard let existing = findProperty(nodeOffset, name) else {
            return setProperty(node, name, value)
        }
        let length = Int(be32(existing + 4))
        let oldPadded = (length + 3) & ~3
        let newPadded = (length + value.count + 3) & ~3
        guard splice(at: existing + 12 + length, remove: oldPadded - length,
                     insert: newPadded - length) else { return false }
        put32(existing + 4, UInt32(length + value.count))
        if value.count > 0 {
            buffer.advanced(by: existing + 12 + length)
                  .copyMemory(from: value.baseAddress!, byteCount: value.count)
        }
        for k in (length + value.count)..<newPadded {
            buffer.storeBytes(of: UInt8(0), toByteOffset: existing + 12 + k, as: UInt8.self)
        }
        return true
    }

    @discardableResult
    mutating func deleteProperty(_ node: NodeRef, _ name: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let nodeOffset = offset(node), let at = findProperty(nodeOffset, name) else { return false }
        let total = 12 + ((Int(be32(at + 4)) + 3) & ~3)
        return splice(at: at, remove: total, insert: 0)
    }

    // MARK: - nodes

    mutating func addSubnode(_ parent: NodeRef, named name: UnsafeBufferPointer<UInt8>) -> NodeRef? {
        guard let parentOffset = offset(parent) else { return nil }
        let at = afterProperties(parentOffset)                 // before the first child
        let nameBytes = (name.count + 1 + 3) & ~3
        guard splice(at: at, remove: 0, insert: 4 + nameBytes + 4) else { return nil }
        put32(at, FDT.tokenBeginNode)
        for k in 0..<nameBytes {
            buffer.storeBytes(of: k < name.count ? name[k] : 0, toByteOffset: at + 4 + k, as: UInt8.self)
        }
        put32(at + 4 + nameBytes, FDT.tokenEndNode)
        return retain(at)
    }

    mutating func subnodeOrAdd(_ parent: NodeRef, named name: UnsafeBufferPointer<UInt8>) -> NodeRef? {
        if let existing = child(parent, named: name) { return existing }
        return addSubnode(parent, named: name)
    }

    mutating func deleteNode(_ node: NodeRef) -> Bool {
        guard let at = offset(node) else { return false }
        guard at != structOffset else { return false }         // not the root
        return splice(at: at, remove: endOfNode(at) + 4 - at, insert: 0)
    }

    /// Rename in place — `framebuffer` becomes `framebuffer@9e262c000`, and
    /// a surviving `core7` becomes `core3`.
    mutating func renameNode(_ node: NodeRef, to name: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let at = offset(node) else { return false }
        let old = (view.name(of: at).count + 1 + 3) & ~3
        let new = (name.count + 1 + 3) & ~3
        guard splice(at: at + 4, remove: old, insert: new) else { return false }
        for k in 0..<new {
            buffer.storeBytes(of: k < name.count ? name[k] : 0, toByteOffset: at + 4 + k, as: UInt8.self)
        }
        return true
    }

    // MARK: - reservations and phandles

    /// Append a `/memreserve/` entry unless an identical one is already there.
    mutating func addReservation(_ address: UInt64, _ size: UInt64) -> Bool {
        var at = Self.headerSize
        while at + 16 <= structOffset {
            let a = load64(at), s = load64(at + 8)
            if a == 0 && s == 0 { break }
            if a == address && s == size { return true }
            at += 16
        }
        guard freeSpace >= 16 else { return false }
        // The entry goes where the terminator is; everything after shifts up.
        let tail = totalSize - at
        if tail > 0 {
            buffer.advanced(by: at + 16).copyMemory(from: buffer.advanced(by: at), byteCount: tail)
        }
        store64(at, address)
        store64(at + 8, size)
        structOffset += 16
        for slot in 0..<Self.maxReferences where live & (UInt16(1) << UInt16(slot)) != 0 {
            setReference(slot, reference(slot) + 16)
        }
        writeHeader()
        return true
    }

    /// The node's `phandle`, generating and writing one if it has none.
    mutating func phandleOrAssign(_ node: NodeRef) -> UInt32? {
        if let existing = property(node, "phandle")?.u32 ?? property(node, "linux,phandle")?.u32 {
            return existing
        }
        var next: UInt32 = 0
        view.forEachNode { other, _ in
            if let v = view.property(other, "phandle")?.u32 ?? view.property(other, "linux,phandle")?.u32 {
                if v != 0xffff_ffff && v > next { next = v }
            }
            return true
        }
        let phandle = next &+ 1
        var scratch: UInt32 = 0
        let ok = withUnsafeMutableBytes(of: &scratch) { raw -> Bool in
            let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            let key: StaticString = "phandle"
            return key.withUTF8Buffer { name in
                setProperty(node, name, FDTEditor.be32Bytes(phandle, into: p))
            }
        }
        return ok ? phandle : nil
    }

    // MARK: - typed writers

    mutating func setU32(_ node: NodeRef, _ name: UnsafeBufferPointer<UInt8>, _ value: UInt32) -> Bool {
        var scratch: UInt32 = 0
        return withUnsafeMutableBytes(of: &scratch) { raw in
            let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            return setProperty(node, name, FDTEditor.be32Bytes(value, into: p))
        }
    }

    mutating func setU64(_ node: NodeRef, _ name: UnsafeBufferPointer<UInt8>, _ value: UInt64) -> Bool {
        var scratch: UInt64 = 0
        return withUnsafeMutableBytes(of: &scratch) { raw in
            let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            return setProperty(node, name, FDTEditor.be64Bytes(value, into: p))
        }
    }

    mutating func setString(_ node: NodeRef, _ name: UnsafeBufferPointer<UInt8>, _ value: StaticString) -> Bool {
        value.withUTF8Buffer { setString(node, name, $0) }
    }

    mutating func setEmpty(_ node: NodeRef, _ name: UnsafeBufferPointer<UInt8>) -> Bool {
        setProperty(node, name, UnsafeBufferPointer(start: nil, count: 0))
    }

    mutating func appendU32(_ node: NodeRef, _ name: UnsafeBufferPointer<UInt8>, _ value: UInt32) -> Bool {
        var scratch: UInt32 = 0
        return withUnsafeMutableBytes(of: &scratch) { raw in
            let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            return appendToProperty(node, name, FDTEditor.be32Bytes(value, into: p))
        }
    }

    /// A NUL-terminated string from bytes that may not have one.
    ///
    /// Written as the bytes and then the terminator rather than as a
    /// terminated copy, because the value can be any length — a kernel command
    /// line runs past any scratch buffer worth putting on the stack, and a
    /// silently truncated command line is a boot that fails for no visible
    /// reason.
    mutating func setString(_ node: NodeRef, _ name: UnsafeBufferPointer<UInt8>,
                            _ value: UnsafeBufferPointer<UInt8>) -> Bool {
        setProperty(node, name, value) && appendNul(node, name)
    }

    /// One more string on a string list: `memory-region-names`, and every
    /// other property a device tree spells as NUL-separated words.
    mutating func appendString(_ node: NodeRef, _ name: UnsafeBufferPointer<UInt8>,
                               _ value: UnsafeBufferPointer<UInt8>) -> Bool {
        appendToProperty(node, name, value) && appendNul(node, name)
    }

    mutating func appendString(_ node: NodeRef, _ name: UnsafeBufferPointer<UInt8>,
                               _ value: StaticString) -> Bool {
        value.withUTF8Buffer { appendString(node, name, $0) }
    }

    private mutating func appendNul(_ node: NodeRef, _ name: UnsafeBufferPointer<UInt8>) -> Bool {
        var nul: UInt8 = 0
        return withUnsafeMutableBytes(of: &nul) { raw in
            appendToProperty(node, name,
                             UnsafeBufferPointer(start: raw.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                                 count: 1))
        }
    }

    /// An address and a size in as many cells as the parent asks for — a
    /// `reg`, in other words, which is most of what a loader writes.
    mutating func setRegPair(_ node: NodeRef, _ name: UnsafeBufferPointer<UInt8>,
                             address: UInt64, size: UInt64,
                             cells: (address: Int, size: Int)) -> Bool {
        var scratch: (UInt64, UInt64) = (0, 0)
        return withUnsafeMutableBytes(of: &scratch) { raw in
            setProperty(node, name, Self.regPair(address, size, cells, into: raw))
        }
    }

    /// A second range on a `reg` that already has one — how a `/memory` node
    /// with holes in it gets built, one region at a time, without a buffer
    /// big enough for all thirty-two of them.
    mutating func appendRegPair(_ node: NodeRef, _ name: UnsafeBufferPointer<UInt8>,
                               address: UInt64, size: UInt64,
                               cells: (address: Int, size: Int)) -> Bool {
        var scratch: (UInt64, UInt64) = (0, 0)
        return withUnsafeMutableBytes(of: &scratch) { raw in
            appendToProperty(node, name, Self.regPair(address, size, cells, into: raw))
        }
    }

    private static func regPair(_ address: UInt64, _ size: UInt64,
                                _ cells: (address: Int, size: Int),
                                into raw: UnsafeMutableRawBufferPointer) -> UnsafeBufferPointer<UInt8> {
        let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
        let n = FDTEditor.cellBytes(address, cells: cells.address, into: p)
        let m = FDTEditor.cellBytes(size, cells: cells.size, into: p + n)
        return UnsafeBufferPointer(start: p, count: n + m)
    }

    mutating func appendU64(_ node: NodeRef, _ name: UnsafeBufferPointer<UInt8>, _ value: UInt64) -> Bool {
        var scratch: UInt64 = 0
        return withUnsafeMutableBytes(of: &scratch) { raw in
            let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            return appendToProperty(node, name, FDTEditor.be64Bytes(value, into: p))
        }
    }

    // MARK: - the splice, and the bookkeeping around it

    private static let headerSize = 40

    private init(buffer: UnsafeMutableRawPointer, capacity: Int, structOffset: Int,
                 structSize: Int, stringsSize: Int,
                 references: (Int, Int, Int, Int, Int, Int, Int, Int,
                              Int, Int, Int, Int, Int, Int, Int, Int)) {
        self.buffer = buffer
        self.capacity = capacity
        self.structOffset = structOffset
        self.structSize = structSize
        self.stringsSize = stringsSize
        self.references = references
    }

    /// Open a hole in the struct block, or close one. Everything above the
    /// splice — the rest of the struct block and the whole strings block —
    /// moves, and so does every live reference above it. References inside
    /// what was removed die.
    private mutating func splice(at offset: Int, remove: Int, insert: Int) -> Bool {
        let delta = insert - remove
        guard delta <= freeSpace else { return false }
        let tail = totalSize - (offset + remove)
        if tail > 0 {
            buffer.advanced(by: offset + insert)
                  .copyMemory(from: buffer.advanced(by: offset + remove), byteCount: tail)
        }
        structSize += delta
        for slot in 0..<Self.maxReferences where live & (UInt16(1) << UInt16(slot)) != 0 {
            let at = reference(slot)
            if at >= offset + remove {
                setReference(slot, at + delta)
            } else if at >= offset {
                live &= ~(UInt16(1) << UInt16(slot))          // it was in what we removed
            }
        }
        writeHeader()
        return true
    }

    /// The offset of `name` in the strings block, adding it if it is new.
    private mutating func intern(_ name: UnsafeBufferPointer<UInt8>) -> Int? {
        let strings = structOffset + structSize
        var at = 0
        while at < stringsSize {
            var end = at
            while end < stringsSize && byte(strings + end) != 0 { end += 1 }
            if end - at == name.count {
                var same = true
                for k in 0..<name.count where byte(strings + at + k) != name[k] { same = false }
                if same { return at }
            }
            at = end + 1
        }
        guard freeSpace >= name.count + 1 else { return nil }
        let offset = stringsSize
        for k in 0..<name.count {
            buffer.storeBytes(of: name[k], toByteOffset: strings + offset + k, as: UInt8.self)
        }
        buffer.storeBytes(of: UInt8(0), toByteOffset: strings + offset + name.count, as: UInt8.self)
        stringsSize += name.count + 1
        writeHeader()
        return offset
    }

    private func writeProperty(at offset: Int, nameOffset: Int, value: UnsafeBufferPointer<UInt8>) {
        put32(offset, FDT.tokenProp)
        put32(offset + 4, UInt32(value.count))
        put32(offset + 8, UInt32(nameOffset))
        if value.count > 0 {
            buffer.advanced(by: offset + 12).copyMemory(from: value.baseAddress!, byteCount: value.count)
        }
        for k in value.count..<((value.count + 3) & ~3) {
            buffer.storeBytes(of: UInt8(0), toByteOffset: offset + 12 + k, as: UInt8.self)
        }
    }

    /// The node's own property of that name, or nil.
    private func findProperty(_ node: Int, _ name: UnsafeBufferPointer<UInt8>) -> Int? {
        let strings = structOffset + structSize
        var at = firstToken(after: node)
        while at + 4 <= structOffset + structSize {
            switch be32(at) {
            case FDT.tokenProp:
                let length = Int(be32(at + 4)), nameOffset = Int(be32(at + 8))
                var end = nameOffset
                while end < stringsSize && byte(strings + end) != 0 { end += 1 }
                if end - nameOffset == name.count {
                    var same = true
                    for k in 0..<name.count where byte(strings + nameOffset + k) != name[k] { same = false }
                    if same { return at }
                }
                at = (at + 12 + length + 3) & ~3
            case FDT.tokenNop:
                at += 4
            default:
                return nil                                    // a child or the end
            }
        }
        return nil
    }

    /// Where a new property goes: ahead of the node's first child.
    private func insertionPoint(_ node: Int) -> Int {
        var at = firstToken(after: node)
        while at + 4 <= structOffset + structSize {
            switch be32(at) {
            case FDT.tokenProp:
                at = (at + 12 + Int(be32(at + 4)) + 3) & ~3
            case FDT.tokenNop:
                at += 4
            default:
                return at
            }
        }
        return at
    }

    /// The offset of the node's own END_NODE token.
    /// Where a new child goes: straight after the parent's properties, which is
    /// *before* any children it already has.
    ///
    /// That is libfdt's placement ("try to place the new node after the
    /// parent's properties" — `fdt_add_subnode_namelen`), and matching it is
    /// what makes our `/reserved-memory` come out in m1n1's order rather than
    /// reversed. Node order is not semantics, but `/memory` lists the reserved
    /// regions in the order it walks them, so it is observable — and it was the
    /// last property in the tree still unlike m1n1's.
    private func afterProperties(_ node: Int) -> Int {
        var at = firstToken(after: node)
        while at + 4 <= structOffset + structSize {
            switch be32(at) {
            case FDT.tokenProp:
                at = (at + 12 + Int(be32(at + 4)) + 3) & ~3
            case FDT.tokenNop:
                at += 4
            default:
                return at                                     // a child, or the end
            }
        }
        return at
    }

    private func endOfNode(_ node: Int) -> Int {
        var at = firstToken(after: node)
        var depth = 0
        while at + 4 <= structOffset + structSize {
            switch be32(at) {
            case FDT.tokenBeginNode:
                depth += 1
                at = firstToken(after: at)
            case FDT.tokenEndNode:
                if depth == 0 { return at }
                depth -= 1
                at += 4
            case FDT.tokenProp:
                at = (at + 12 + Int(be32(at + 4)) + 3) & ~3
            case FDT.tokenNop:
                at += 4
            default:
                return at
            }
        }
        return at
    }

    private func firstToken(after node: Int) -> Int {
        var n = 0
        while node + 4 + n < structOffset + structSize && byte(node + 4 + n) != 0 { n += 1 }
        return (node + 4 + n + 1 + 3) & ~3
    }

    private mutating func writeHeader() {
        put32(0, FDT.magic)
        put32(4, UInt32(totalSize))
        put32(8, UInt32(structOffset))
        put32(12, UInt32(structOffset + structSize))
        put32(16, UInt32(Self.headerSize))
        put32(20, 17)
        put32(24, 16)
        put32(32, UInt32(stringsSize))
        put32(36, UInt32(structSize))
    }

    // MARK: - the reference table

    private mutating func retain(_ offset: Int) -> NodeRef? {
        for slot in 0..<Self.maxReferences where live & (UInt16(1) << UInt16(slot)) == 0 {
            setReference(slot, offset)
            live |= UInt16(1) << UInt16(slot)
            return NodeRef(slot: slot)
        }
        return nil
    }

    private func offset(_ node: NodeRef) -> Int? {
        guard node.slot >= 0, node.slot < Self.maxReferences,
              live & (UInt16(1) << UInt16(node.slot)) != 0 else { return nil }
        return reference(node.slot)
    }

    private func reference(_ slot: Int) -> Int {
        withUnsafeBytes(of: references) { $0.loadUnaligned(fromByteOffset: slot * 8, as: Int.self) }
    }

    private mutating func setReference(_ slot: Int, _ value: Int) {
        withUnsafeMutableBytes(of: &references) {
            $0.storeBytes(of: value, toByteOffset: slot * 8, as: Int.self)
        }
    }

    // MARK: - raw access

    private func be32(_ offset: Int) -> UInt32 {
        buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self).byteSwapped
    }
    private func put32(_ offset: Int, _ value: UInt32) {
        buffer.storeBytes(of: value.byteSwapped, toByteOffset: offset, as: UInt32.self)
    }
    private func load64(_ offset: Int) -> UInt64 {
        buffer.loadUnaligned(fromByteOffset: offset, as: UInt64.self).byteSwapped
    }
    private func store64(_ offset: Int, _ value: UInt64) {
        buffer.storeBytes(of: value.byteSwapped, toByteOffset: offset, as: UInt64.self)
    }
    private func byte(_ offset: Int) -> UInt8 {
        buffer.load(fromByteOffset: offset, as: UInt8.self)
    }

    /// A NUL-terminated copy of `bytes`, for the duration of the call.
}

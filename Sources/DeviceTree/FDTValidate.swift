// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// A structural audit of a flattened tree.
//
// The failure this exists to catch is the one that cost a day: a tree that
// `dtc` prints without complaint and a payload dies on. A wrong
// size_dt_strings, a property whose length runs off the end of the struct
// block, two properties of the same name on one node, a name that is not
// terminated — none of those stop a reader that only ever looks at the parts
// it cares about, and all of them are fatal to one that walks the whole tree.
//
// Free on the host, so the tests run it after every mutation.

extension FDT {
    enum Defect {
        case sizes                  // the header's blocks do not fit in totalSize
        case alignment              // struct not 4-byte aligned, reservations not 8
        case overlappingBlocks      // reservations, struct and strings tread on each other
        case unterminatedReservations
        case unbalancedTokens       // a node opened and not closed, or closed too often
        case missingEnd             // the struct block does not end in FDT_END
        case badToken
        case unterminatedName       // a node name with no NUL before the end of the block
        case propertyOverruns       // a property's length runs past the struct block
        case badStringOffset        // a property name points outside the strings block
        case duplicateProperty      // two properties of one name on one node
        case duplicatePhandle       // two nodes claiming the same phandle
    }

    /// nil when the tree is structurally sound.
    func validate() -> Defect? {
        let structEnd = structOffset + structSize
        guard structOffset >= 0, structSize >= 4, stringsSize >= 0,
              structEnd <= totalSize, stringsOffset + stringsSize <= totalSize,
              memRsvOffset >= 0, memRsvOffset <= totalSize
        else { return .sizes }
        guard structOffset % 4 == 0, memRsvOffset % 8 == 0 else { return .alignment }

        // The three blocks, in the order a v17 tree puts them.
        var rsvLen = 0
        var terminated = false
        while memRsvOffset + rsvLen + 16 <= totalSize {
            let a = word64(memRsvOffset + rsvLen), s = word64(memRsvOffset + rsvLen + 8)
            rsvLen += 16
            if a == 0 && s == 0 { terminated = true; break }
        }
        guard terminated else { return .unterminatedReservations }
        guard memRsvOffset + rsvLen <= structOffset else { return .overlappingBlocks }
        guard structEnd <= stringsOffset || stringsOffset + stringsSize <= structOffset else {
            return .overlappingBlocks
        }

        var offset = structOffset
        var depth = 0
        var sawEnd = false
        // Where the current node's properties begin, for the duplicate check.
        var nodeStart = -1
        var phandleCount = 0

        while offset + 4 <= structEnd {
            switch word32(offset) {
            case Self.tokenBeginNode:
                var n = 0
                while offset + 4 + n < structEnd && byte(offset + 4 + n) != 0 { n += 1 }
                guard offset + 4 + n < structEnd else { return .unterminatedName }
                depth += 1
                offset = (offset + 4 + n + 1 + 3) & ~3
                nodeStart = offset

            case Self.tokenEndNode:
                depth -= 1
                guard depth >= 0 else { return .unbalancedTokens }
                offset += 4
                nodeStart = -1

            case Self.tokenProp:
                guard offset + 12 <= structEnd else { return .propertyOverruns }
                let length = Int(word32(offset + 4)), nameOffset = Int(word32(offset + 8))
                guard length >= 0, offset + 12 + length <= structEnd else { return .propertyOverruns }
                guard nameOffset >= 0, nameOffset < stringsSize else { return .badStringOffset }
                guard depth > 0 else { return .unbalancedTokens }
                let name = string(at: stringsOffset + nameOffset)
                if nodeStart >= 0, duplicated(name, in: nodeStart, before: offset, limit: structEnd) {
                    return .duplicateProperty
                }
                if FDT.equals(name, "phandle") || FDT.equals(name, "linux,phandle") {
                    phandleCount += 1
                }
                offset = (offset + 12 + length + 3) & ~3

            case Self.tokenNop:
                offset += 4

            case Self.tokenEnd:
                sawEnd = true
                offset = structEnd

            default:
                return .badToken
            }
        }
        guard depth == 0 else { return .unbalancedTokens }
        guard sawEnd else { return .missingEnd }
        if phandleCount > 1, duplicatePhandle() { return .duplicatePhandle }
        return nil
    }

    // MARK: - the small readers this needs, kept local to the audit

    private func word32(_ offset: Int) -> UInt32 {
        base.loadUnaligned(fromByteOffset: offset, as: UInt32.self).byteSwapped
    }
    private func word64(_ offset: Int) -> UInt64 {
        base.loadUnaligned(fromByteOffset: offset, as: UInt64.self).byteSwapped
    }
    private func byte(_ offset: Int) -> UInt8 {
        base.load(fromByteOffset: offset, as: UInt8.self)
    }
    private func string(at offset: Int) -> UnsafeBufferPointer<UInt8> {
        let p = base.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
        var n = 0
        while offset + n < totalSize && p[n] != 0 { n += 1 }
        return UnsafeBufferPointer(start: p, count: n)
    }

    /// Does `name` already appear as a property of the node whose body starts
    /// at `from`, before `before`? Nodes carry a handful of properties, so a
    /// rescan is cheaper than anything that would need memory.
    private func duplicated(_ name: UnsafeBufferPointer<UInt8>, in from: Int, before: Int,
                            limit: Int) -> Bool {
        var offset = from
        while offset + 12 <= before {
            switch word32(offset) {
            case Self.tokenProp:
                let length = Int(word32(offset + 4)), nameOffset = Int(word32(offset + 8))
                if nameOffset < stringsSize, FDT.equals(string(at: stringsOffset + nameOffset), name) {
                    return true
                }
                offset = (offset + 12 + length + 3) & ~3
            case Self.tokenNop:
                offset += 4
            default:
                return false                     // a child node began: no more of ours
            }
        }
        return false
    }

    private func duplicatePhandle() -> Bool {
        var clash = false
        forEachNode { node, _ in
            guard let value = property(node, "phandle")?.u32
                             ?? property(node, "linux,phandle")?.u32 else { return true }
            var seen = 0
            forEachNode { other, _ in
                if let v = property(other, "phandle")?.u32 ?? property(other, "linux,phandle")?.u32,
                   v == value { seen += 1 }
                return seen < 2
            }
            if seen > 1 { clash = true; return false }
            return true
        }
        return clash
    }
}

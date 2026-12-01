// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Walking a FAT32 directory, matching a name, and reading a file out.
//
// Names are the fiddly half. A file has up to two of them: the 8.3 name stored
// in its own entry as eleven space-padded upper-case bytes (`LOADER  EFI`), and
// optionally a long name spread backwards across the entries *before* it, two
// bytes per character, thirteen characters at a time. Matching has to try both,
// case-insensitively, because FAT is case-insensitive and nobody types
// `LOADER  EFI`.
//
// The long-name chain is tied to its 8.3 entry by a checksum of those eleven
// bytes. Deleting a file can leave the chain behind; without the checksum a
// stale chain would lend its name to whatever entry happened to follow it.

extension FAT32 {
    /// One directory entry, as the walk hands it over. `name` points into the
    /// caller's scratch and is only valid until the next entry.
    struct Listing {
        let entry: Entry
        let name: UnsafeBufferPointer<UInt8>
        let isLongName: Bool
    }

    /// ASCII case folding, which this codebase did not have.
    static func upper(_ character: UInt8) -> UInt8 {
        character >= UInt8(ascii: "a") && character <= UInt8(ascii: "z")
            ? character - 32 : character
    }

    static func equalIgnoringCase(_ a: UnsafeBufferPointer<UInt8>,
                                  _ b: UnsafeBufferPointer<UInt8>) -> Bool {
        guard a.count == b.count else { return false }
        for i in 0..<a.count where upper(a[i]) != upper(b[i]) { return false }
        return true
    }

    /// The checksum that ties a long-name chain to its 8.3 entry. Eleven bytes
    /// of the short name, rotated right and added.
    static func shortNameChecksum(_ raw: UnsafeRawPointer) -> UInt8 {
        var sum: UInt8 = 0
        for i in 0..<11 {
            let byte = raw.loadUnaligned(fromByteOffset: i, as: UInt8.self)
            sum = (sum >> 1) | (sum << 7)
            sum = sum &+ byte
        }
        return sum
    }

    /// `LOADER  EFI` becomes `LOADER.EFI`. Returns how many bytes were written.
    static func formatShortName(_ raw: UnsafeRawPointer,
                                into out: UnsafeMutableBufferPointer<UInt8>) -> Int {
        guard out.count >= 12 else { return 0 }
        var at = 0
        for i in 0..<8 {
            let byte = raw.loadUnaligned(fromByteOffset: i, as: UInt8.self)
            if byte == UInt8(ascii: " ") { break }
            // 0x05 stands in for 0xE5, which marks a deleted entry and so
            // cannot be stored literally as the first character.
            out[at] = (i == 0 && byte == 0x05) ? 0xe5 : byte
            at += 1
        }
        var extensionLength = 0
        for i in 8..<11 where raw.loadUnaligned(fromByteOffset: i, as: UInt8.self)
            != UInt8(ascii: " ") { extensionLength = i - 7 }
        if extensionLength > 0 {
            out[at] = UInt8(ascii: ".")
            at += 1
            for i in 8..<(8 + extensionLength) {
                out[at] = raw.loadUnaligned(fromByteOffset: i, as: UInt8.self)
                at += 1
            }
        }
        return at
    }

    /// Walk a directory, handing each real entry to `body`, which returns false
    /// to stop.
    ///
    /// `cluster` is the directory's first cluster; 0 means the root, which is
    /// also what a subdirectory's `..` says when its parent is the root.
    ///
    /// Skipped, because none of them is a file: the volume label, deleted
    /// entries, `.` and `..`, and the long-name fragments themselves — those are
    /// accumulated and handed over as the `name` of the entry they belong to.
    ///
    /// `scratch` must hold one cluster; `fatScratch` one sector; `nameScratch`
    /// at least 256 bytes.
    @discardableResult
    func forEachEntry<D: BlockDevice>(
        _ device: D, inCluster cluster: UInt32,
        scratch: UnsafeMutableRawBufferPointer,
        fatScratch: UnsafeMutableRawBufferPointer,
        nameScratch: UnsafeMutableBufferPointer<UInt8>,
        _ body: (Listing) -> Bool
    ) -> Bool {
        let clusterBytes = Int(bytesPerCluster)
        guard scratch.count >= clusterBytes, let data = scratch.baseAddress,
              nameScratch.count >= 256, let names = nameScratch.baseAddress
        else { return false }

        var current = cluster == 0 ? rootCluster : cluster
        var cachedFATSector = UInt64.max
        // A chain cannot be longer than the volume has clusters. A corrupt one
        // that loops therefore ends instead of hanging the machine.
        var visited: UInt32 = 0

        // Accumulated across entries, because a long name is spread backwards
        // over the ones preceding its 8.3 entry.
        var longLength = 0
        var longChecksum: UInt8 = 0
        var longValid = false

        while visited <= clusterCount {
            guard let lba = sector(ofCluster: current),
                  device.read(lba: lba, count: Int(sectorsPerCluster), into: data)
            else { return false }

            var offset = 0
            while offset + 32 <= clusterBytes {
                let at = data.advanced(by: offset)
                offset += 32
                let first = at.loadUnaligned(fromByteOffset: 0, as: UInt8.self)
                if first == 0x00 { return true }      // nothing after this
                if first == 0xe5 {                    // deleted
                    longValid = false
                    continue
                }
                let attributes = at.loadUnaligned(fromByteOffset: 11, as: UInt8.self)

                if attributes & Attributes.longName == Attributes.longName {
                    // A fragment. Sequence is in the low bits; 0x40 marks the
                    // last fragment, which is the *first* one on disk.
                    let sequence = Int(first & 0x3f)
                    if first & 0x40 != 0 {
                        longLength = 0
                        longChecksum = at.loadUnaligned(fromByteOffset: 13, as: UInt8.self)
                        longValid = sequence >= 1 && sequence <= 20
                    }
                    guard longValid, sequence >= 1,
                          at.loadUnaligned(fromByteOffset: 13, as: UInt8.self) == longChecksum
                    else { longValid = false; continue }

                    // Thirteen UCS-2 units per fragment, in three runs at
                    // offsets 1, 14 and 28. Written out rather than looped over
                    // a literal array, because a literal allocates and this runs
                    // once per directory entry.
                    var characters = 0
                    var bad = false
                    let base = (sequence - 1) * 13
                    for slot in 0..<13 {
                        let byteOffset: Int
                        switch slot {
                        case 0..<5: byteOffset = 1 + slot * 2
                        case 5..<11: byteOffset = 14 + (slot - 5) * 2
                        default: byteOffset = 28 + (slot - 11) * 2
                        }
                        let unit = at.loadUnaligned(fromByteOffset: byteOffset, as: UInt16.self)
                        if unit == 0x0000 || unit == 0xffff { continue }
                        // This is a bootloader; the names it needs are ASCII,
                        // and guessing at anything else would be inventing bytes.
                        if unit > 0x7f { bad = true; continue }
                        let index = base + characters
                        if index < 255 { names[index] = UInt8(unit) }
                        characters += 1
                    }
                    if bad { longValid = false; continue }
                    longLength = max(longLength, min(base + characters, 255))
                    continue
                }

                if attributes & Attributes.volumeLabel != 0 {
                    longValid = false
                    continue                          // the label is not a file
                }
                // `.` and `..` are the directory and its parent, not entries.
                if first == UInt8(ascii: ".") {
                    longValid = false
                    continue
                }

                let entry = Entry(
                    cluster: (UInt32(at.loadUnaligned(fromByteOffset: 20, as: UInt16.self)) << 16)
                        | UInt32(at.loadUnaligned(fromByteOffset: 26, as: UInt16.self)),
                    size: at.loadUnaligned(fromByteOffset: 28, as: UInt32.self),
                    attributes: attributes)

                // The checksum is what stops a chain orphaned by a deletion
                // lending its name to whatever entry follows it.
                let useLong = longValid && longLength > 0
                    && Self.shortNameChecksum(at) == longChecksum
                var length = longLength
                if !useLong {
                    length = Self.formatShortName(
                        at, into: UnsafeMutableBufferPointer(start: names, count: 256))
                }
                longValid = false
                longLength = 0

                let name = UnsafeBufferPointer(start: names, count: length)
                if !body(Listing(entry: entry, name: name, isLongName: useLong)) {
                    return true
                }
            }

            guard let following = next(device, after: current, fatScratch: fatScratch,
                                       cachedSector: &cachedFATSector) else { return true }
            current = following
            visited += 1
        }
        return true                                   // chain too long: stop, do not hang
    }

    /// Resolve a `/`-separated path.
    ///
    /// The component walk is a plain loop over indices rather than a recursive
    /// helper: in Embedded Swift a recursive nested function
    /// capturing locals is heap-boxed and traps, and `FDT.nodeWithParent`
    /// avoids closures in its own path split for the same reason.
    func find<D: BlockDevice>(_ device: D, path: UnsafeBufferPointer<UInt8>,
                              scratch: UnsafeMutableRawBufferPointer,
                              fatScratch: UnsafeMutableRawBufferPointer,
                              nameScratch: UnsafeMutableBufferPointer<UInt8>) -> Entry? {
        var directory: UInt32 = 0                     // 0 means the root
        var result: Entry? = nil
        var index = 0

        while index < path.count {
            while index < path.count, path[index] == UInt8(ascii: "/") { index += 1 }
            if index >= path.count { break }
            var end = index
            while end < path.count, path[end] != UInt8(ascii: "/") { end += 1 }
            let component = UnsafeBufferPointer(start: path.baseAddress! + index,
                                                count: end - index)
            index = end

            // A component may not follow the one before it unless that one was
            // a directory, which is what stops `/loader.efi/x` reading a file
            // as though it held entries.
            if let previous = result, !previous.isDirectory { return nil }

            var found: Entry? = nil
            forEachEntry(device, inCluster: directory, scratch: scratch,
                         fatScratch: fatScratch, nameScratch: nameScratch) { listing in
                if Self.equalIgnoringCase(listing.name, component) {
                    found = listing.entry
                    return false
                }
                return true
            }
            guard let entry = found else { return nil }
            result = entry
            directory = entry.cluster
        }
        return result
    }

    /// Read a file's bytes.
    ///
    /// Returns how many were copied, or nil if the read failed or `out` is too
    /// small — a short read looks like a truncated payload, which is worse than
    /// no payload at all.
    ///
    /// Whole clusters go straight into the caller's buffer, and contiguous runs
    /// of them are read in one command: on the fixture's `loader.efi` that turns
    /// 586 device reads into one. The final partial cluster goes through
    /// `scratch`, because a file's size is almost never a whole number of
    /// clusters and reading the last one directly would write past the end of
    /// what the caller asked for.
    func read<D: BlockDevice>(_ device: D, _ entry: Entry,
                              into out: UnsafeMutableRawBufferPointer,
                              scratch: UnsafeMutableRawBufferPointer,
                              fatScratch: UnsafeMutableRawBufferPointer) -> Int? {
        guard !entry.isDirectory else { return nil }
        let wanted = Int(entry.size)
        guard wanted <= out.count, let destination = out.baseAddress else { return nil }
        if wanted == 0 { return 0 }

        let clusterBytes = Int(bytesPerCluster)
        guard scratch.count >= clusterBytes, let tail = scratch.baseAddress,
              entry.cluster >= 2 else { return nil }

        var cachedFATSector = UInt64.max
        var written = 0
        var current: UInt32? = entry.cluster
        var visited: UInt32 = 0

        // The whole clusters first, coalescing contiguous runs.
        while written + clusterBytes <= wanted, visited <= clusterCount {
            guard let cluster = current, let lba = sector(ofCluster: cluster) else { return nil }
            let wholeLeft = UInt32((wanted - written) / clusterBytes)
            let (length, following) = run(device, from: cluster, limit: wholeLeft,
                                          fatScratch: fatScratch,
                                          cachedSector: &cachedFATSector)
            guard device.read(lba: lba, count: Int(length * sectorsPerCluster),
                              into: destination.advanced(by: written)) else { return nil }
            written += Int(length) * clusterBytes
            current = following
            visited += length
        }

        // Then whatever is left of the last cluster.
        if written < wanted {
            guard let cluster = current, let lba = sector(ofCluster: cluster),
                  device.read(lba: lba, count: Int(sectorsPerCluster), into: tail)
            else { return nil }
            destination.advanced(by: written)
                .copyMemory(from: tail, byteCount: wanted - written)
            written = wanted
        }
        return written == wanted ? wanted : nil
    }
}

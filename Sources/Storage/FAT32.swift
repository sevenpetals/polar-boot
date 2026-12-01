// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// FAT32, read-only: enough to open a path on an EFI system partition and read
// the bytes out.
//
// A bootloader needs one thing from a filesystem — give me this file — and
// FAT32 is what an ESP is. So there is no write path, no rename, no allocation:
// the whole of it is "walk the path, walk the chain, copy the bytes".
//
// What the format actually does, rather than what a summary of it suggests, and
// each of these is a trap that fails silently:
//
//   * **The volume label is a directory entry.** It sits first in the root with
//     `attr & 0x08` and it is not a file. Treat it as one and the first thing a
//     listing shows is a lie.
//   * **Long filenames come *before* the 8.3 entry they belong to, in reverse
//     order.** Sequence 1 is nearest the 8.3 entry, and the one carrying 0x40
//     is furthest away. They are tied to it by a checksum of the 8.3 name, and
//     verifying that is what stops a chain orphaned by a deletion from matching
//     the wrong file.
//   * **`..` in a subdirectory has cluster 0**, which means the root — not
//     cluster 0, which does not exist. Following it literally walks into the FAT.
//   * **The FAT type is decided by the cluster count**, not by the `"FAT32   "`
//     string at offset 82, which the spec says outright is for display. A FAT16
//     volume read as FAT32 reads the wrong table and finds plausible garbage.
//
// Everything is bounded. A corrupt chain that points at itself terminates
// instead of hanging the machine, because a bootloader that hangs is a machine
// somebody has to walk over to.

struct FAT32 {
    let bytesPerSector: UInt32
    let sectorsPerCluster: UInt32
    let reservedSectors: UInt32
    let fatCount: UInt32
    let sectorsPerFAT: UInt32
    let rootCluster: UInt32
    /// First data sector, and how many clusters there are. Both are derived, and
    /// `clusterCount` is what bounds every walk.
    let firstDataSector: UInt32
    let clusterCount: UInt32

    var bytesPerCluster: UInt32 { bytesPerSector * sectorsPerCluster }

    /// End-of-chain. Anything at or above this ends a chain; the low 28 bits are
    /// the cluster number, the top four are reserved and must be masked off.
    static let endOfChain: UInt32 = 0x0fff_fff8
    static let clusterMask: UInt32 = 0x0fff_ffff
    static let minimumFAT32Clusters: UInt32 = 65525

    struct Attributes {
        static let readOnly: UInt8 = 0x01
        static let hidden: UInt8 = 0x02
        static let system: UInt8 = 0x04
        static let volumeLabel: UInt8 = 0x08
        static let directory: UInt8 = 0x10
        /// A long-filename fragment: every attribute bit at once, which is how
        /// a reader that predates them skips the entry.
        static let longName: UInt8 = 0x0f
    }

    struct Entry {
        let cluster: UInt32
        let size: UInt32
        let attributes: UInt8

        var isDirectory: Bool { attributes & Attributes.directory != 0 }
        var isVolumeLabel: Bool { attributes & Attributes.volumeLabel != 0 }
    }

    /// Mount. nil for anything that is not a FAT32 we can read — including a
    /// FAT12 or FAT16, which are refused rather than misread.
    ///
    /// `scratch` needs one block.
    init?<D: BlockDevice>(_ device: D, scratch: UnsafeMutableRawBufferPointer) {
        let blockSize = Int(device.blockSize)
        guard blockSize >= 512, scratch.count >= blockSize,
              let boot = scratch.baseAddress,
              device.read(lba: 0, count: 1, into: boot) else { return nil }

        guard boot.loadUnaligned(fromByteOffset: 510, as: UInt16.self) == 0xaa55
        else { return nil }

        bytesPerSector = UInt32(boot.loadUnaligned(fromByteOffset: 11, as: UInt16.self))
        sectorsPerCluster = UInt32(boot.loadUnaligned(fromByteOffset: 13, as: UInt8.self))
        reservedSectors = UInt32(boot.loadUnaligned(fromByteOffset: 14, as: UInt16.self))
        fatCount = UInt32(boot.loadUnaligned(fromByteOffset: 16, as: UInt8.self))
        let rootEntries = boot.loadUnaligned(fromByteOffset: 17, as: UInt16.self)
        let totalSectors16 = UInt32(boot.loadUnaligned(fromByteOffset: 19, as: UInt16.self))
        let sectorsPerFAT16 = UInt32(boot.loadUnaligned(fromByteOffset: 22, as: UInt16.self))
        let totalSectors32 = boot.loadUnaligned(fromByteOffset: 32, as: UInt32.self)
        sectorsPerFAT = boot.loadUnaligned(fromByteOffset: 36, as: UInt32.self)
        rootCluster = boot.loadUnaligned(fromByteOffset: 44, as: UInt32.self)

        // Every LBA below is computed in the filesystem's own sectors, so if
        // they were not the device's blocks each one would be wrong by a
        // factor. On a 4 K-native disk the ESP is formatted 4 K and they agree;
        // refuse rather than silently read the wrong place if they ever do not.
        guard bytesPerSector == device.blockSize else { return nil }
        guard sectorsPerCluster > 0, sectorsPerCluster & (sectorsPerCluster - 1) == 0,
              sectorsPerCluster <= 128,
              reservedSectors > 0, fatCount > 0, fatCount <= 2,
              rootEntries == 0,                 // non-zero means FAT12/16
              sectorsPerFAT16 == 0,
              sectorsPerFAT > 0 else { return nil }

        let totalSectors = totalSectors32 != 0 ? totalSectors32 : totalSectors16
        let fatSectors = fatCount * sectorsPerFAT
        guard totalSectors > reservedSectors + fatSectors else { return nil }
        firstDataSector = reservedSectors + fatSectors
        let dataSectors = totalSectors - firstDataSector
        clusterCount = dataSectors / sectorsPerCluster

        // The spec's own rule, and the only correct one: the type is the cluster
        // count. The "FAT32   " string at offset 82 is documentation.
        guard clusterCount >= Self.minimumFAT32Clusters else { return nil }
        // The table has to be able to hold an entry per cluster, or the volume
        // describes itself inconsistently and nothing below can be trusted.
        guard UInt64(sectorsPerFAT) * UInt64(bytesPerSector) / 4
                >= UInt64(clusterCount) + 2 else { return nil }
        guard rootCluster >= 2, rootCluster < clusterCount + 2 else { return nil }
        guard totalSectors <= UInt32(truncatingIfNeeded: device.blockCount) ||
              UInt64(totalSectors) <= device.blockCount else { return nil }
    }

    /// Where a cluster's data starts, as a device LBA.
    func sector(ofCluster cluster: UInt32) -> UInt64? {
        guard cluster >= 2, cluster < clusterCount + 2 else { return nil }
        return UInt64(firstDataSector + (cluster - 2) * sectorsPerCluster)
    }

    /// What follows `cluster` in the chain, or nil at the end.
    ///
    /// `fatScratch` holds one sector of the table. The caller keeps it across
    /// calls so a walk down a chain that stays inside one sector — which is
    /// 1024 clusters' worth — costs one read, not one per link.
    func next<D: BlockDevice>(_ device: D, after cluster: UInt32,
                              fatScratch: UnsafeMutableRawBufferPointer,
                              cachedSector: inout UInt64) -> UInt32? {
        guard cluster >= 2, cluster < clusterCount + 2,
              let start = fatScratch.baseAddress,
              fatScratch.count >= Int(bytesPerSector) else { return nil }
        let byteOffset = UInt64(cluster) * 4
        let sector = UInt64(reservedSectors) + byteOffset / UInt64(bytesPerSector)
        if sector != cachedSector {
            guard device.read(lba: sector, count: 1, into: start) else { return nil }
            cachedSector = sector
        }
        let within = Int(byteOffset % UInt64(bytesPerSector))
        let raw = start.loadUnaligned(fromByteOffset: within, as: UInt32.self)
            & Self.clusterMask
        guard raw < Self.endOfChain, raw >= 2, raw < clusterCount + 2 else { return nil }
        return raw
    }

    /// The longest run of clusters starting at `cluster` that is contiguous on
    /// disk, capped at `limit`.
    ///
    /// This is the difference between a 300 KB file costing one device read and
    /// costing 586 of them. With one NVMe command in flight at a time that is
    /// not a micro-optimisation.
    func run<D: BlockDevice>(_ device: D, from cluster: UInt32, limit: UInt32,
                             fatScratch: UnsafeMutableRawBufferPointer,
                             cachedSector: inout UInt64) -> (length: UInt32, next: UInt32?) {
        var length: UInt32 = 1
        var current = cluster
        while length < limit {
            guard let following = next(device, after: current, fatScratch: fatScratch,
                                       cachedSector: &cachedSector) else {
                return (length, nil)
            }
            if following != current + 1 { return (length, following) }
            current = following
            length += 1
        }
        return (length, next(device, after: current, fatScratch: fatScratch,
                             cachedSector: &cachedSector))
    }
}

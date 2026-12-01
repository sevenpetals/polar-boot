// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
import Foundation
@testable import PolarBootCore

/// FAT32, against a volume macOS made and macOS filled in.
///
/// `newfs_msdos` laid out the filesystem and macOS mounted it and wrote the
/// files, so the directory entries, the long-filename chains and the cluster
/// allocation are the operating system's work. Every assertion is against
/// `manifest512.json`, which carries each file's size and the CRC32 the *host*
/// computed — never against this code's own idea of the layout.
///
///     python3 Tools/make_esp_image.py build --out /tmp/esp --sector 512
///     POLAR_ESP=/tmp/esp swift test --filter FAT32Tests
final class FAT32Tests: XCTestCase {

    private struct Manifest: Decodable {
        struct Partition: Decodable { let first_lba: UInt64; let last_lba: UInt64 }
        struct File: Decodable { let size: Int; let crc32: UInt32 }
        let image: String
        let sector_size: UInt32
        let partition: Partition
        let files: [String: File]
    }

    /// Counts what the filesystem asks of the device, so "one read, not 586" is
    /// a claim a test can falsify rather than a comment.
    private final class Counter {
        var reads = 0
        var blocks = 0
    }

    private struct CountingDevice<Base: BlockDevice>: BlockDevice {
        let base: Base
        let counter: Counter
        var blockSize: UInt32 { base.blockSize }
        var blockCount: UInt64 { base.blockCount }
        func read(lba: UInt64, count: Int, into buffer: UnsafeMutableRawPointer) -> Bool {
            counter.reads += 1
            counter.blocks += count
            return base.read(lba: lba, count: count, into: buffer)
        }
    }

    private var manifest: Manifest!
    private var image: [UInt8]!

    override func setUpWithError() throws {
        guard let dir = ProcessInfo.processInfo.environment["POLAR_ESP"] else {
            throw XCTSkip("set POLAR_ESP to a directory from Tools/make_esp_image.py")
        }
        let root = URL(fileURLWithPath: NSString(string: dir).expandingTildeInPath)
        manifest = try JSONDecoder().decode(
            Manifest.self,
            from: try Data(contentsOf: root.appendingPathComponent("manifest512.json")))
        image = [UInt8](try Data(contentsOf:
            root.appendingPathComponent(manifest.image)))
        try XCTSkipIf(manifest.files.isEmpty,
                      "this image was not populated; rebuild it at 512-byte sectors")
    }

    /// The ESP as a device, with the counter, plus the three scratch buffers the
    /// reader wants. Everything a test needs, in the shape the real caller uses.
    private func withVolume(
        _ body: (CountingDevice<PartitionDevice<BufferDevice>>, FAT32, Counter,
                 UnsafeMutableRawBufferPointer,      // one cluster
                 UnsafeMutableRawBufferPointer,      // one sector, the FAT cache
                 UnsafeMutableBufferPointer<UInt8>   // names
                ) -> Void
    ) {
        let first = manifest.partition.first_lba
        let count = manifest.partition.last_lba - first + 1
        image.withUnsafeBytes { raw in
            let whole = BufferDevice(raw.baseAddress!, bytes: UInt64(image.count),
                                     blockSize: manifest.sector_size)
            // The real stack: a partition window onto the disk, which is what
            // GPT hands a filesystem and what clamps a corrupt size field. The
            // counter sits above it, where the filesystem's own requests are.
            let part = PartitionDevice(whole, firstLBA: first, blockCount: count)
            let counter = Counter()
            let device = CountingDevice(base: part, counter: counter)

            let sector = Int(manifest.sector_size)
            let sectorBuffer = UnsafeMutableRawBufferPointer.allocate(byteCount: sector,
                                                                      alignment: 16)
            defer { sectorBuffer.deallocate() }
            guard let fat = FAT32(device, scratch: sectorBuffer) else {
                return XCTFail("did not mount")
            }
            let cluster = UnsafeMutableRawBufferPointer.allocate(
                byteCount: Int(fat.bytesPerCluster), alignment: 16)
            defer { cluster.deallocate() }
            let names = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: 256)
            defer { names.deallocate() }
            names.initialize(repeating: 0)

            counter.reads = 0
            counter.blocks = 0
            body(device, fat, counter, cluster, sectorBuffer, names)
        }
    }

    private func bytes(_ text: String, _ body: (UnsafeBufferPointer<UInt8>) -> Void) {
        var array = Array(text.utf8)
        array.withUnsafeBufferPointer(body)
    }

    // MARK: - the BPB

    func testTheVolumeMountsWithTheGeometryNewfsChose() {
        withVolume { _, fat, _, _, _, _ in
            // From `newfs_msdos`'s own summary line, recorded in the manifest's
            // `newfs` field: bps=512 spc=1 res=32 nft=2 spf=1008 rdcl=2.
            XCTAssertEqual(fat.bytesPerSector, 512)
            XCTAssertEqual(fat.sectorsPerCluster, 1)
            XCTAssertEqual(fat.reservedSectors, 32)
            XCTAssertEqual(fat.fatCount, 2)
            XCTAssertEqual(fat.sectorsPerFAT, 1008)
            XCTAssertEqual(fat.rootCluster, 2)
            XCTAssertEqual(fat.firstDataSector, 32 + 2 * 1008)
            XCTAssertGreaterThanOrEqual(fat.clusterCount, FAT32.minimumFAT32Clusters)
        }
    }

    // MARK: - reading the files macOS wrote

    private func readAndCheck(_ path: String) {
        guard let expected = manifest.files[path] else {
            return XCTFail("\(path) is not in the manifest")
        }
        withVolume { device, fat, counter, cluster, fatScratch, names in
            var entry: FAT32.Entry? = nil
            bytes("/" + path) { p in
                entry = fat.find(device, path: p, scratch: cluster,
                                 fatScratch: fatScratch, nameScratch: names)
            }
            guard let found = entry else { return XCTFail("\(path) not found") }
            XCTAssertEqual(Int(found.size), expected.size, path)
            XCTAssertFalse(found.isDirectory, path)

            let out = UnsafeMutableRawBufferPointer.allocate(
                byteCount: max(expected.size, 1), alignment: 16)
            defer { out.deallocate() }
            let read = fat.read(device, found, into: out, scratch: cluster,
                                fatScratch: fatScratch)
            XCTAssertEqual(read, expected.size, path)
            var crc = CRC32()
            crc.update(UnsafeRawBufferPointer(start: out.baseAddress!,
                                              count: expected.size))
            XCTAssertEqual(crc.value, expected.crc32,
                           "\(path): CRC32 does not match what the host computed")
        }
    }

    func testAFileOfManyClustersReadsBackByteIdentical() {
        readAndCheck("loader.efi")            // 300000 bytes, 586 clusters
    }

    func testAFileInASubdirectoryIsFound() {
        readAndCheck("EFI/BOOT/BOOTAA64.EFI") // two levels down
    }

    func testAFileSmallerThanOneClusterReadsBack() {
        readAndCheck("m1n1/boot.bin")         // 5 bytes
    }

    func testAFileFoundByItsLongNameReadsBack() {
        readAndCheck("a-long-file-name-needing-lfn.txt")
    }

    /// The claim that makes this reader usable with one NVMe command in flight.
    /// `loader.efi` is 586 clusters in a single contiguous run, so coalescing
    /// should cost one read for the data.
    func testAContiguousFileCostsOneReadNotOnePerCluster() {
        withVolume { device, fat, counter, cluster, fatScratch, names in
            var entry: FAT32.Entry? = nil
            bytes("/loader.efi") { p in
                entry = fat.find(device, path: p, scratch: cluster,
                                 fatScratch: fatScratch, nameScratch: names)
            }
            guard let found = entry else { return XCTFail("not found") }
            let out = UnsafeMutableRawBufferPointer.allocate(byteCount: 300_000,
                                                             alignment: 16)
            defer { out.deallocate() }
            counter.reads = 0
            counter.blocks = 0
            XCTAssertEqual(fat.read(device, found, into: out, scratch: cluster,
                                    fatScratch: fatScratch), 300_000)
            // The arithmetic, because "few" is not a test. 300000 bytes at
            // 512-byte clusters is 585 whole clusters plus a 480-byte tail, and
            // clusters 5..590 are contiguous. So the reads are:
            //
            //   1  the whole run, in a single multi-block command
            //   5  FAT sectors crossed — 128 entries per 512-byte sector, and
            //      entries 5..590 span sectors 32..36
            //   1  the partial tail cluster
            //
            // Seven. Without coalescing it would be 586 plus the same FAT
            // traffic, and with one NVMe command in flight that is the
            // difference between instant and several seconds.
            XCTAssertLessThanOrEqual(counter.reads, 8,
                                     "586 clusters must not cost 586 reads")
            XCTAssertGreaterThanOrEqual(counter.blocks, 586,
                                        "but all 586 clusters must be fetched")
        }
    }

    // MARK: - what a listing does and does not contain

    func testTheRootListsItsEntriesAndNotTheVolumeLabel() {
        withVolume { device, fat, _, cluster, fatScratch, names in
            var seen: [String] = []
            fat.forEachEntry(device, inCluster: 0, scratch: cluster,
                             fatScratch: fatScratch, nameScratch: names) { listing in
                seen.append(String(decoding: listing.name, as: UTF8.self))
                return true
            }
            XCTAssertTrue(seen.contains("LOADER.EFI"), "\(seen)")
            XCTAssertTrue(seen.contains("EFI"), "\(seen)")
            XCTAssertTrue(seen.contains("M1N1"), "\(seen)")
            // The volume label is an entry with attr & 0x08 and it is not a file.
            XCTAssertFalse(seen.contains("TESTESP"), "the volume label is not a file")
            // macOS leaves this on every volume it touches; skipping its
            // long-name chain correctly is the point.
            XCTAssertTrue(seen.contains(".fseventsd"), "\(seen)")
            XCTAssertTrue(seen.contains("a-long-file-name-needing-lfn.txt"), "\(seen)")
        }
    }

    func testASubdirectoryListingExcludesDotAndDotDot() {
        withVolume { device, fat, _, cluster, fatScratch, names in
            var entry: FAT32.Entry? = nil
            bytes("/EFI") { p in
                entry = fat.find(device, path: p, scratch: cluster,
                                 fatScratch: fatScratch, nameScratch: names)
            }
            guard let efi = entry, efi.isDirectory else { return XCTFail("no /EFI") }
            var seen: [String] = []
            fat.forEachEntry(device, inCluster: efi.cluster, scratch: cluster,
                             fatScratch: fatScratch, nameScratch: names) { listing in
                seen.append(String(decoding: listing.name, as: UTF8.self))
                return true
            }
            XCTAssertEqual(seen, ["BOOT"], "`.` and `..` are not entries")
        }
    }

    // MARK: - matching

    func testMatchingIsCaseInsensitive() {
        withVolume { device, fat, _, cluster, fatScratch, names in
            var upper: UInt32 = 0
            var lower: UInt32 = 0
            bytes("/LOADER.EFI") { p in
                upper = fat.find(device, path: p, scratch: cluster,
                                 fatScratch: fatScratch, nameScratch: names)?.cluster ?? 0
            }
            bytes("/loader.efi") { p in
                lower = fat.find(device, path: p, scratch: cluster,
                                 fatScratch: fatScratch, nameScratch: names)?.cluster ?? 0
            }
            XCTAssertNotEqual(upper, 0)
            XCTAssertEqual(upper, lower)
        }
    }

    func testLeadingAndRepeatedSlashesAreTolerated() {
        withVolume { device, fat, _, cluster, fatScratch, names in
            for path in ["/EFI/BOOT/BOOTAA64.EFI", "EFI/BOOT/BOOTAA64.EFI",
                         "//EFI//BOOT//BOOTAA64.EFI", "/EFI/BOOT/BOOTAA64.EFI/"] {
                var size: UInt32 = 0
                bytes(path) { p in
                    size = fat.find(device, path: p, scratch: cluster,
                                    fatScratch: fatScratch, nameScratch: names)?.size ?? 0
                }
                XCTAssertEqual(size, 137, path)
            }
        }
    }

    // MARK: - the refusals

    func testAPathThatDoesNotExistIsNotFound() {
        withVolume { device, fat, _, cluster, fatScratch, names in
            for path in ["/nope.efi", "/EFI/nope/x", "/EFI/BOOT/nope"] {
                var found = true
                bytes(path) { p in
                    found = fat.find(device, path: p, scratch: cluster,
                                     fatScratch: fatScratch, nameScratch: names) != nil
                }
                XCTAssertFalse(found, path)
            }
        }
    }

    /// `/loader.efi/x` must not read a file as though it held directory entries.
    func testAComponentUnderAFileIsRefused() {
        withVolume { device, fat, _, cluster, fatScratch, names in
            var found = true
            bytes("/loader.efi/x") { p in
                found = fat.find(device, path: p, scratch: cluster,
                                 fatScratch: fatScratch, nameScratch: names) != nil
            }
            XCTAssertFalse(found)
        }
    }

    func testReadingIntoTooSmallABufferIsRefusedNotTruncated() {
        // A short read looks exactly like a truncated payload, which is worse
        // than no payload.
        withVolume { device, fat, _, cluster, fatScratch, names in
            var entry: FAT32.Entry? = nil
            bytes("/loader.efi") { p in
                entry = fat.find(device, path: p, scratch: cluster,
                                 fatScratch: fatScratch, nameScratch: names)
            }
            guard let found = entry else { return XCTFail("not found") }
            let small = UnsafeMutableRawBufferPointer.allocate(byteCount: 1024,
                                                               alignment: 16)
            defer { small.deallocate() }
            XCTAssertNil(fat.read(device, found, into: small, scratch: cluster,
                                  fatScratch: fatScratch))
        }
    }

    func testADirectoryIsNotReadableAsAFile() {
        withVolume { device, fat, _, cluster, fatScratch, names in
            var entry: FAT32.Entry? = nil
            bytes("/EFI") { p in
                entry = fat.find(device, path: p, scratch: cluster,
                                 fatScratch: fatScratch, nameScratch: names)
            }
            guard let efi = entry else { return XCTFail("no /EFI") }
            let out = UnsafeMutableRawBufferPointer.allocate(byteCount: 4096, alignment: 16)
            defer { out.deallocate() }
            XCTAssertNil(fat.read(device, efi, into: out, scratch: cluster,
                                  fatScratch: fatScratch))
        }
    }

    /// The whole point of deciding the type by cluster count: a FAT16 volume
    /// read as FAT32 finds a plausible-looking table full of nothing.
    func testAVolumeTooSmallForFAT32IsRefused() {
        withVolume { _, fat, _, _, _, _ in
            XCTAssertGreaterThanOrEqual(fat.clusterCount, FAT32.minimumFAT32Clusters)
        }
        // Take the real boot sector and claim a smaller volume, chosen so that
        // every *other* guard still passes and only the cluster-count rule can
        // reject it: 6144 sectors is more than reserved(32) + FATs(2*1008), the
        // FAT is still big enough for the clusters it would have, and it is well
        // inside the device — but 4096 clusters is far short of FAT32's 65525.
        // (Checked by removing the rule and watching this test go red.)
        let first = Int(manifest.partition.first_lba * UInt64(manifest.sector_size))
        var damaged = image!
        withUnsafeBytes(of: UInt32(6144).littleEndian) { raw in
            for i in 0..<4 { damaged[first + 32 + i] = raw[i] }
        }
        damaged.withUnsafeBytes { raw in
            let device = BufferDevice(raw.baseAddress!.advanced(by: first),
                                      bytes: UInt64(damaged.count - first),
                                      blockSize: manifest.sector_size)
            let scratch = UnsafeMutableRawBufferPointer.allocate(
                byteCount: Int(manifest.sector_size), alignment: 16)
            defer { scratch.deallocate() }
            XCTAssertNil(FAT32(device, scratch: scratch),
                         "a volume with too few clusters is not FAT32")
        }
    }

    func testAVolumeWhoseSectorSizeDisagreesWithTheDeviceDoesNotMount() {
        // Every LBA the filesystem computes is in its own sectors, so if those
        // are not the device's blocks each one is wrong by a factor.
        //
        // This pins the outcome, not one particular guard: a 512-byte-sector
        // volume presented on a 4096-byte device is inconsistent in several
        // ways at once, and more than one check will refuse it. The explicit
        // `bytesPerSector == device.blockSize` rule is there for the cases the
        // others would miss, and it is deliberately not claimed to be isolated
        // here — removing it alone does not turn this red.
        withVolume { _, _, _, _, _, _ in }          // the good case mounts
        let first = Int(manifest.partition.first_lba * UInt64(manifest.sector_size))
        image.withUnsafeBytes { raw in
            let device = BufferDevice(raw.baseAddress!.advanced(by: first),
                                      bytes: UInt64(image.count - first),
                                      blockSize: 4096)      // wrong on purpose
            let scratch = UnsafeMutableRawBufferPointer.allocate(byteCount: 4096,
                                                                  alignment: 16)
            defer { scratch.deallocate() }
            XCTAssertNil(FAT32(device, scratch: scratch))
        }
    }

    // MARK: - the pieces, on bytes we control

    /// A long-name chain is tied to its 8.3 entry by a checksum of the eleven
    /// short-name bytes. Deleting a file can leave the chain behind; without the
    /// check a stale chain lends its name to whatever entry follows it.
    ///
    /// Here the checksum is corrupted in all three fragments, so the chain no
    /// longer belongs to `A-LONG~1TXT`: the long name must stop matching, and
    /// the file must still be reachable by its short name.
    func testALongNameChainWithTheWrongChecksumIsNotUsed() {
        let first = Int(manifest.partition.first_lba * UInt64(manifest.sector_size))
        var damaged = image!
        // The root directory's first cluster, and the checksum byte of every
        // long-name fragment in it (offset 13 of a 32-byte entry, attr == 0x0f).
        let rootByte = first + Int((32 + 2 * 1008) * manifest.sector_size)
        var patched = 0
        for entry in stride(from: rootByte, to: rootByte + Int(manifest.sector_size), by: 32) {
            if damaged[entry + 11] == 0x0f, damaged[entry + 13] == 0x67 {
                damaged[entry + 13] ^= 0xff
                patched += 1
            }
        }
        XCTAssertEqual(patched, 3, "expected three long-name fragments to corrupt")

        damaged.withUnsafeBytes { raw in
            let whole = BufferDevice(raw.baseAddress!, bytes: UInt64(damaged.count),
                                     blockSize: manifest.sector_size)
            let count = manifest.partition.last_lba - manifest.partition.first_lba + 1
            let device = PartitionDevice(whole, firstLBA: manifest.partition.first_lba,
                                         blockCount: count)
            let sectorBuffer = UnsafeMutableRawBufferPointer.allocate(
                byteCount: Int(manifest.sector_size), alignment: 16)
            defer { sectorBuffer.deallocate() }
            guard let fat = FAT32(device, scratch: sectorBuffer) else {
                return XCTFail("did not mount")
            }
            let cluster = UnsafeMutableRawBufferPointer.allocate(
                byteCount: Int(fat.bytesPerCluster), alignment: 16)
            defer { cluster.deallocate() }
            let names = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: 256)
            defer { names.deallocate() }
            names.initialize(repeating: 0)

            var byLongName = true
            bytes("/a-long-file-name-needing-lfn.txt") { p in
                byLongName = fat.find(device, path: p, scratch: cluster,
                                      fatScratch: sectorBuffer, nameScratch: names) != nil
            }
            XCTAssertFalse(byLongName, "an orphaned chain must not lend its name")

            var byShortName: UInt32 = 0
            bytes("/A-LONG~1.TXT") { p in
                byShortName = fat.find(device, path: p, scratch: cluster,
                                       fatScratch: sectorBuffer, nameScratch: names)?.size ?? 0
            }
            XCTAssertEqual(byShortName, 11, "the file is still there under its 8.3 name")
        }
    }

    func testTheShortNameIsFormattedTheWayItIsWritten() {
        func format(_ raw: String) -> String {
            var input = Array(raw.utf8)
            var out = [UInt8](repeating: 0, count: 16)
            var length = 0
            input.withUnsafeBytes { source in
                out.withUnsafeMutableBufferPointer { destination in
                    length = FAT32.formatShortName(source.baseAddress!, into: destination)
                }
            }
            return String(decoding: out[0..<length], as: UTF8.self)
        }
        XCTAssertEqual(format("LOADER  EFI"), "LOADER.EFI")
        XCTAssertEqual(format("EFI        "), "EFI")
        XCTAssertEqual(format("A-LONG~1TXT"), "A-LONG~1.TXT")
        XCTAssertEqual(format("BOOT       "), "BOOT")
    }

    func testTheShortNameChecksumIsTheOneOnDisk() {
        // The fixture's `A-LONG~1TXT` carries checksum 0x67 in all three of its
        // long-name fragments, read out of the image with python.
        var name = Array("A-LONG~1TXT".utf8)
        let sum = name.withUnsafeBytes { FAT32.shortNameChecksum($0.baseAddress!) }
        XCTAssertEqual(sum, 0x67)
    }

    func testCaseFoldingIsASCIIOnly() {
        func equal(_ a: String, _ b: String) -> Bool {
            var left = Array(a.utf8), right = Array(b.utf8)
            return left.withUnsafeBufferPointer { l in
                right.withUnsafeBufferPointer { r in
                    FAT32.equalIgnoringCase(l, r)
                }
            }
        }
        XCTAssertTrue(equal("loader.efi", "LOADER.EFI"))
        XCTAssertTrue(equal("LoAdEr.EfI", "lOaDeR.eFi"))
        XCTAssertFalse(equal("loader.efi", "loader.ef"))
        XCTAssertFalse(equal("loader.efi", "loader.efj"))
        // Only a..z moves; nothing else is touched.
        XCTAssertFalse(equal("{", "["))
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
import Foundation
@testable import PolarBootCore

/// GPT, against a disk image macOS itself agrees is a GPT.
///
/// `Tools/make_esp_image.py` builds the image and `diskutil` was used to confirm
/// that macOS reads it as a `GUID_partition_scheme` with the partition UUID the
/// script wrote — so this is checked against something independent, not against
/// the script's own idea of the layout. The manifest beside the image carries
/// the GUIDs and the LBA range, and that is what the assertions use.
///
///     python3 Tools/make_esp_image.py build --out /tmp/esp --sector 512
///     POLAR_ESP=/tmp/esp swift test --filter GPTTests
///
/// Without `POLAR_ESP` the image-backed tests skip; the synthetic ones always
/// run, because the interesting cases are the refusals and those need bytes we
/// control.
final class GPTTests: XCTestCase {

    // MARK: - what the fixture says

    private struct Manifest: Decodable {
        struct Partition: Decodable {
            let type_guid: String
            let unique_guid: String
            let first_lba: UInt64
            let last_lba: UInt64
        }
        let image: String
        let sector_size: UInt32
        let disk_guid: String
        let partition: Partition
    }

    private func fixture(sector: Int) throws -> (image: [UInt8], manifest: Manifest) {
        guard let dir = ProcessInfo.processInfo.environment["POLAR_ESP"] else {
            throw XCTSkip("set POLAR_ESP to a directory from Tools/make_esp_image.py")
        }
        let root = URL(fileURLWithPath: NSString(string: dir).expandingTildeInPath)
        let manifest = try JSONDecoder().decode(
            Manifest.self,
            from: try Data(contentsOf: root.appendingPathComponent("manifest\(sector).json")))
        let image = [UInt8](try Data(contentsOf:
            root.appendingPathComponent(manifest.image)))
        return (image, manifest)
    }

    /// `GUID.parse` takes a byte buffer or a `StaticString` — the bare-metal
    /// code has no `String` — so the manifest's text is converted here.
    private func guid(_ text: String) -> GUID {
        var bytes = Array(text.utf8)
        guard let parsed = bytes.withUnsafeBufferPointer({ GUID.parse($0) }) else {
            XCTFail("could not parse \(text)")
            return GUID()
        }
        return parsed
    }

    private func withDevice<T>(_ bytes: [UInt8], blockSize: UInt32,
                               _ body: (BufferDevice) -> T) -> T {
        bytes.withUnsafeBytes { raw in
            body(BufferDevice(raw.baseAddress!, bytes: UInt64(bytes.count),
                              blockSize: blockSize))
        }
    }

    private func scratch(_ count: Int, _ body: (UnsafeMutableRawBufferPointer) -> Void) {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: count,
                                                            alignment: 16)
        defer { buffer.deallocate() }
        buffer.initializeMemory(as: UInt8.self, repeating: 0)
        body(buffer)
    }

    // MARK: - GUID

    func testAGUIDIsStoredMixedEndian() {
        // The trap: the first three fields are byte-swapped on disk and the last
        // two are not. Getting this wrong finds no partition, which looks
        // exactly like the partition not being there.
        guard let guid = GUID.parse("C12A7328-F81F-11D2-BA4B-00A0C93EC93B") else {
            return XCTFail("did not parse")
        }
        let expected: [UInt8] = [0x28, 0x73, 0x2a, 0xc1, 0x1f, 0xf8, 0xd2, 0x11,
                                 0xba, 0x4b, 0x00, 0xa0, 0xc9, 0x3e, 0xc9, 0x3b]
        withUnsafeBytes(of: guid.bytes) { raw in
            XCTAssertEqual(Array(raw), expected)
        }
        XCTAssertEqual(guid, GUID.efiSystem)
    }

    func testAGUIDRoundTripsThroughItsText() {
        let text = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
        guard let guid = GUID.parse("AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE") else {
            return XCTFail("did not parse")
        }
        var out = [UInt8](repeating: 0, count: 36)
        let written = out.withUnsafeMutableBufferPointer { guid.format(into: $0) }
        XCTAssertEqual(written, 36)
        XCTAssertEqual(String(decoding: out, as: UTF8.self), text)
    }

    func testLowerCaseAndUndashedGUIDsParseTheSame() {
        XCTAssertEqual(GUID.parse("c12a7328-f81f-11d2-ba4b-00a0c93ec93b"),
                       GUID.efiSystem)
        XCTAssertEqual(GUID.parse("C12A7328F81F11D2BA4B00A0C93EC93B"),
                       GUID.efiSystem)
    }

    func testAGUIDThatIsNearlyRightIsRefused() {
        // Nearly right is worse than wrong: it selects another partition.
        XCTAssertNil(GUID.parse("C12A7328-F81F-11D2-BA4B-00A0C93EC93"))    // short
        XCTAssertNil(GUID.parse("C12A7328-F81F-11D2-BA4B-00A0C93EC93BB"))  // long
        XCTAssertNil(GUID.parse("G12A7328-F81F-11D2-BA4B-00A0C93EC93B"))   // not hex
        XCTAssertNil(GUID.parse(""))
    }

    // MARK: - the real image, at both sector sizes

    func testTheHeaderAndPartitionMatchTheManifest() throws {
        for sector in [512, 4096] {
            let (image, manifest) = try fixture(sector: sector)
            XCTAssertEqual(manifest.sector_size, UInt32(sector))
            withDevice(image, blockSize: UInt32(sector)) { device in
                scratch(sector) { header in
                    guard let gpt = GPT(device, scratch: header) else {
                        return XCTFail("no GPT at \(sector)-byte sectors")
                    }
                    XCTAssertEqual(gpt.diskGUID, guid(manifest.disk_guid))
                    XCTAssertEqual(gpt.entrySize, 128)

                    scratch(gpt.entryBlocks(blockSize: UInt32(sector)) * sector) { entries in
                        var seen: [GPT.Partition] = []
                        XCTAssertTrue(gpt.forEachPartition(device, scratch: entries) {
                            seen.append($0); return true
                        })
                        XCTAssertEqual(seen.count, 1, "\(sector): one partition")
                        let esp = seen[0]
                        XCTAssertEqual(esp.type, guid(manifest.partition.type_guid))
                        XCTAssertEqual(esp.unique, guid(manifest.partition.unique_guid))
                        XCTAssertEqual(esp.firstLBA, manifest.partition.first_lba)
                        XCTAssertEqual(esp.lastLBA, manifest.partition.last_lba)
                    }
                }
            }
        }
    }

    /// PARTUUID means the partition's *unique* GUID. Every ESP everywhere shares
    /// one type GUID, so matching on the type finds "an ESP", which is not the
    /// same question.
    func testLookupByUniqueGUIDFindsThePartition() throws {
        let (image, manifest) = try fixture(sector: 512)
        withDevice(image, blockSize: 512) { device in
            scratch(512) { header in
                guard let gpt = GPT(device, scratch: header) else { return XCTFail("no GPT") }
                scratch(gpt.entryBlocks(blockSize: 512) * 512) { entries in
                    let unique = guid(manifest.partition.unique_guid)
                    let found = gpt.partition(device, unique: unique, scratch: entries)
                    XCTAssertEqual(found?.firstLBA, manifest.partition.first_lba)

                    XCTAssertNil(gpt.partition(
                        device, unique: GUID.parse("00000000-0000-0000-0000-000000000001")!,
                        scratch: entries))

                    XCTAssertEqual(
                        gpt.firstPartition(device, type: .efiSystem, scratch: entries)?.unique,
                        unique)
                }
            }
        }
    }

    /// Reading the header at the wrong offset is the mistake this machine
    /// invites, because its sectors are 4096 and almost every example is 512.
    /// `myLBA == 1` is what catches it.
    func testTheWrongSectorSizeIsRefusedRatherThanMisread() throws {
        let (image, _) = try fixture(sector: 4096)
        withDevice(image, blockSize: 512) { device in       // wrong on purpose
            scratch(512) { header in
                XCTAssertNil(GPT(device, scratch: header),
                             "a 4096-byte-sector disk read as 512 must not parse")
            }
        }
    }

    /// A partition device is a window, and a filesystem inside it must not be
    /// able to read its way out.
    func testAPartitionDeviceIsClamped() throws {
        let (image, manifest) = try fixture(sector: 512)
        withDevice(image, blockSize: 512) { device in
            let count = manifest.partition.last_lba - manifest.partition.first_lba + 1
            let part = PartitionDevice(device, firstLBA: manifest.partition.first_lba,
                                       blockCount: count)
            scratch(512) { buffer in
                XCTAssertTrue(part.read(lba: 0, count: 1, into: buffer.baseAddress!))
                // The FAT32 boot sector is the first thing in the partition.
                XCTAssertEqual(buffer.load(fromByteOffset: 0, as: UInt8.self), 0xeb)
                XCTAssertEqual(buffer.loadUnaligned(fromByteOffset: 11, as: UInt16.self), 512)

                XCTAssertFalse(part.read(lba: count, count: 1, into: buffer.baseAddress!))
                XCTAssertFalse(part.read(lba: count - 1, count: 2, into: buffer.baseAddress!))
                XCTAssertFalse(part.read(lba: 0, count: 0, into: buffer.baseAddress!))
            }
        }
    }

    // MARK: - the refusals, on bytes we control

    /// Everything here is a corruption of a known-good image, so a test that
    /// passes for the wrong reason is hard to write.
    private func corrupted(_ sector: Int = 512,
                           _ damage: (inout [UInt8], Int) -> Void) throws -> [UInt8] {
        var (image, _) = try fixture(sector: sector)
        damage(&image, sector)
        return image
    }

    func testABadSignatureIsRefused() throws {
        let image = try corrupted { bytes, sector in bytes[sector] = 0x00 }
        withDevice(image, blockSize: 512) { device in
            scratch(512) { XCTAssertNil(GPT(device, scratch: $0)) }
        }
    }

    func testAHeaderWhoseCRCDoesNotMatchIsRefused() throws {
        // Flip a byte the CRC covers but nothing else reads, so only the CRC
        // can catch it. Without the check this would parse happily.
        let image = try corrupted { bytes, sector in bytes[sector + 40] ^= 0x01 }
        withDevice(image, blockSize: 512) { device in
            scratch(512) { XCTAssertNil(GPT(device, scratch: $0)) }
        }
    }

    func testAHeaderThatDoesNotKnowItsOwnAddressIsRefused() throws {
        // myLBA is the cross-check; corrupt it and fix the CRC so that only
        // the cross-check is left to notice.
        var (image, _) = try fixture(sector: 512)
        image[512 + 24] = 2
        let crc = image.withUnsafeBytes { raw -> UInt32 in
            var c = CRC32()
            c.update(UnsafeRawBufferPointer(start: raw.baseAddress!.advanced(by: 512), count: 16))
            c.update(zeros: 4)
            c.update(UnsafeRawBufferPointer(start: raw.baseAddress!.advanced(by: 512 + 20),
                                            count: 92 - 20))
            return c.value
        }
        withUnsafeBytes(of: crc.littleEndian) { raw in
            for i in 0..<4 { image[512 + 16 + i] = raw[i] }
        }
        withDevice(image, blockSize: 512) { device in
            scratch(512) { XCTAssertNil(GPT(device, scratch: $0)) }
        }
    }

    func testAPartlyWrittenEntryArrayIsRefused() throws {
        // A torn table must not be half believed: the entry CRC is what stops
        // a stale entry being handed out as a live partition.
        let image = try corrupted { bytes, sector in bytes[2 * sector + 33] ^= 0xff }
        withDevice(image, blockSize: 512) { device in
            scratch(512) { header in
                guard let gpt = GPT(device, scratch: header) else { return XCTFail("no GPT") }
                scratch(gpt.entryBlocks(blockSize: 512) * 512) { entries in
                    XCTAssertFalse(gpt.forEachPartition(device, scratch: entries) { _ in true })
                }
            }
        }
    }

    func testTooSmallAScratchBufferIsRefusedNotOverrun() throws {
        let (image, _) = try fixture(sector: 512)
        withDevice(image, blockSize: 512) { device in
            scratch(256) { XCTAssertNil(GPT(device, scratch: $0)) }
            scratch(512) { header in
                guard let gpt = GPT(device, scratch: header) else { return XCTFail("no GPT") }
                scratch(512) { tooSmall in
                    XCTAssertFalse(gpt.forEachPartition(device, scratch: tooSmall) { _ in true })
                }
            }
        }
    }
}

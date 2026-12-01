// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// The firmware segments a coprocessor is already running out of: one
/// `/reserved-memory` node each, an `iommu-addresses` triple saying which
/// device sees it where, and the region's phandle on the device. Three edits
/// per segment across nodes that did not exist when the loop started, which is
/// the shape that made the builder hand out references in the first place.
final class FDTCoprocessorTests: XCTestCase {
    // The two segments this MacBook Air's ADT really has for its ISP.
    private static let first = (physical: UInt64(0x8_00b0_c000), iova: UInt64(0),
                                remap: UInt64(0x8_00b0_c000), size: UInt32(0xa2_4000))
    private static let second = (physical: UInt64(0x8_01b5_0000), iova: UInt64(0xa2_4000),
                                 remap: UInt64(0xf_00a2_4000), size: UInt32(0x43_0000))
    private static let sepfw = (physical: UInt64(0x8_0422_0000), size: UInt64(0x59_c000))

    private func le64(_ v: UInt64) -> [UInt8] { (0..<8).map { UInt8((v >> (UInt64($0) * 8)) & 0xff) } }
    private func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (UInt32($0) * 8)) & 0xff) } }

    private func adt(chip: UInt32 = 0x8103, segments: Bool = true) -> SyntheticADT {
        let root = SyntheticADT("device-tree")
        let chosen = root.child("chosen")
        chosen.bytes("chip-id", le32(chip))
        chosen.child("memory-map").bytes("SEPFW", le64(Self.sepfw.physical) + le64(Self.sepfw.size))
        let objects = chosen.child("boot-object-manifests")
        objects.bytes("lpol", le64(Manifests.lpol) + le64(2895))
        objects.bytes("ibot", le64(Manifests.ibot) + le64(5445))
        let isp = root.child("arm-io").child("isp")
        if segments {
            var ranges: [UInt8] = []
            for s in [Self.first, Self.second] {
                ranges += le64(s.physical) + le64(s.iova) + le64(s.remap) + le32(s.size) + le32(0)
            }
            isp.bytes("segment-ranges", ranges)
        }
        return root
    }

    /// `/ { aliases { isp; sep }; reserved-memory { }; soc { isp@…; sep@… } }`
    private func tree() -> [UInt8] {
        TreeFixtures.edit(TreeFixtures.emptyTree()) { b in
            let root = b.root
            XCTAssertTrue(b.setU32(root, FDT.buf("#address-cells"), 2))
            XCTAssertTrue(b.setU32(root, FDT.buf("#size-cells"), 2))
            let aliases = b.addSubnode(root, named: FDT.buf("aliases"))!
            XCTAssertTrue(b.setString(aliases, FDT.buf("isp"), "/soc/isp@22a000000"))
            XCTAssertTrue(b.setString(aliases, FDT.buf("sep"), "/soc/sep@242400000"))
            b.release(aliases)
            let reserved = b.addSubnode(root, named: FDT.buf("reserved-memory"))!
            XCTAssertTrue(b.setU32(reserved, FDT.buf("#address-cells"), 2))
            XCTAssertTrue(b.setU32(reserved, FDT.buf("#size-cells"), 2))
            b.release(reserved)
            let soc = b.addSubnode(root, named: FDT.buf("soc"))!
            let isp = b.addSubnode(soc, named: FDT.buf("isp@22a000000"))!
            // the carried tree already points the ISP at its heap
            XCTAssertTrue(b.setU32(isp, FDT.buf("memory-region"), 0x3a))
            XCTAssertTrue(b.setString(isp, FDT.buf("memory-region-names"), "heap"))
            b.release(isp)
            let sep = b.addSubnode(soc, named: FDT.buf("sep@242400000"))!
            b.release(sep)
            b.releaseAll()
        }
    }

    /// The two manifests, as a recording: the ADT only names their address, and
    /// the bytes live where a host cannot reach.
    private final class Manifests: MachineEnvironment {
        static let lpol: UInt64 = 0x9_fff6_2b28
        static let ibot: UInt64 = 0x9_fff6_36c8
        /// Memory this object owns, because a fixup is handed a pointer and a
        /// pointer into an Array only lives as long as the closure it came from.
        private var blobs: [UInt64: UnsafeMutableBufferPointer<UInt8>] = [:]
        init(_ contents: [UInt64: [UInt8]]) {
            for (address, bytes) in contents {
                let owned = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: bytes.count)
                _ = owned.initialize(from: bytes)
                blobs[address] = owned
            }
        }
        deinit { for (_, blob) in blobs { blob.deallocate() } }
        func iommuAddress(iommu: UInt64, stream: Int, paddr: UInt64, size: UInt64) -> UInt64? { nil }
        func register32(at address: UInt64) -> UInt32? { nil }
        func bytes(at address: UInt64, count: Int) -> UnsafeBufferPointer<UInt8>? {
            guard let blob = blobs[address], blob.count >= count else { return nil }
            return UnsafeBufferPointer(start: blob.baseAddress!, count: count)
        }
        func writableMemory(at address: UInt64, count: Int) -> UnsafeMutableRawPointer? { nil }
        func powerOn(_ device: StaticString) -> Bool { false }
        func note(_ message: StaticString) {}
        func warn(_ message: StaticString) {}
    }
    private let manifests = Manifests([
        Manifests.lpol: [UInt8](repeating: 0xa1, count: 2895),
        Manifests.ibot: [UInt8](repeating: 0xb2, count: 5445),
    ])

    private func prepared(_ adt: SyntheticADT, remap: Bool = false) -> [UInt8] {
        TreeFixtures.edit(tree()) { b in
            adt.withADT { a in
                XCTAssertTrue(FDTCoprocessor.reserveSEPFirmware(&b, adt: a, environment: manifests))
                XCTAssertTrue(FDTCoprocessor.reserveFirmware(&b, adt: a, adtPath: "/arm-io/isp",
                                                             alternate: "/arm-io/isp0",
                                                             device: "isp", remap: remap,
                                                             iovaBase: FDTCoprocessor.ispIOVABase(a)))
            }
        }
    }

    private func cells(_ bytes: [UInt8], _ path: StaticString, _ name: StaticString) -> [UInt64] {
        TreeFixtures.withTree(bytes) { fdt in
            guard let node = fdt.node(atPath: path), let p = fdt.property(node, name) else { return [] }
            var out: [UInt64] = []
            var i = 0
            while let v = p.u32(at: i) { out.append(UInt64(v)); i += 1 }
            return out
        }
    }

    private func exists(_ bytes: [UInt8], _ path: StaticString) -> Bool {
        TreeFixtures.withTree(bytes) { $0.node(atPath: path) != nil }
    }

    func testEachSegmentBecomesAReservedRegion() {
        let out = prepared(adt())
        XCTAssertTrue(exists(out, "/reserved-memory/asc-firmware@800b0c000"))
        XCTAssertTrue(exists(out, "/reserved-memory/asc-firmware@801b50000"))
        XCTAssertEqual(cells(out, "/reserved-memory/asc-firmware@800b0c000", "reg"),
                       [0x8, 0x00b0_c000, 0, 0xa2_4000])
        TreeFixtures.withTree(out) { fdt in
            let node = fdt.node(atPath: "/reserved-memory/asc-firmware@801b50000")!
            XCTAssertNotNil(fdt.property(node, "no-map"))
            XCTAssertEqual(String(decoding: fdt.property(node, "compatible")!.string, as: UTF8.self),
                           "apple,asc-mem")
        }
    }

    func testTheIOMMUTripleNamesTheDeviceTheIOVAAndTheSize() {
        let out = prepared(adt())
        let device = TreeFixtures.withTree(out) { fdt -> UInt32 in
            fdt.property(fdt.node(atPath: "/soc/isp@22a000000")!, "phandle")!.u32!
        }
        // <phandle, iova(2 cells), size(2 cells)>
        XCTAssertEqual(cells(out, "/reserved-memory/asc-firmware@800b0c000", "iommu-addresses"),
                       [UInt64(device), 0, 0, 0, 0xa2_4000])
        XCTAssertEqual(cells(out, "/reserved-memory/asc-firmware@801b50000", "iommu-addresses"),
                       [UInt64(device), 0, 0xa2_4000, 0, 0x43_0000])
    }

    func testRemapPicksTheOtherIOVA() {
        let out = prepared(adt(), remap: true)
        let triple = cells(out, "/reserved-memory/asc-firmware@801b50000", "iommu-addresses")
        XCTAssertEqual(Array(triple[1...2]), [0xf, 0x00a2_4000])
    }

    func testAChipWithAHighISPWindowGetsItOredIn() {
        let out = prepared(adt(chip: 0x6020))
        let triple = cells(out, "/reserved-memory/asc-firmware@801b50000", "iommu-addresses")
        XCTAssertEqual(Array(triple[1...2]), [0x100, 0x00a2_4000])
    }

    func testTheDeviceKeepsItsOwnRegionsAndGainsTheNewOnes() {
        let out = prepared(adt())
        let regions = cells(out, "/soc/isp@22a000000", "memory-region")
        XCTAssertEqual(regions.count, 3)
        XCTAssertEqual(regions.first, 0x3a, "the heap the tree came with stays first")
        // and no name was appended for them
        TreeFixtures.withTree(out) { fdt in
            let p = fdt.property(fdt.node(atPath: "/soc/isp@22a000000")!, "memory-region-names")!
            XCTAssertEqual(p.length, 5)
        }
    }

    func testTheSEPFirmwareIsReservedWithoutNoMap() {
        let out = prepared(adt())
        XCTAssertEqual(cells(out, "/reserved-memory/sep-firmware", "reg"),
                       [0x8, 0x0422_0000, 0, 0x59_c000])
        TreeFixtures.withTree(out) { fdt in
            let node = fdt.node(atPath: "/reserved-memory/sep-firmware")!
            XCTAssertNil(fdt.property(node, "no-map"),
                         "the kernel is meant to map the SEP firmware, so /memory keeps it")
            let sep = fdt.node(atPath: "/soc/sep@242400000")!
            XCTAssertEqual(fdt.property(sep, "memory-region")?.u32,
                           fdt.property(node, "phandle")?.u32)
            XCTAssertEqual(String(decoding: fdt.property(sep, "memory-region-names")!.string,
                                  as: UTF8.self), "sepfw")
        }
    }

    /// It is also what puts the SEP firmware back into `/memory`, since it
    /// sits below the usable span and is not `no-map`.
    func testTheSEPFirmwareComesBackIntoMemory() {
        let out = TreeFixtures.edit(prepared(adt())) { b in
            let root = b.root
            let memory = b.addSubnode(root, named: FDT.buf("memory@800000000"))!
            XCTAssertTrue(b.setString(memory, FDT.buf("device_type"), "memory"))
            b.release(memory)
            XCTAssertEqual(FDTMemory.setUsableRAM(&b, base: 0x8_0500_0000, size: 0x1_0000_0000,
                                                  pageSize: 16 * 1024), .ok)
        }
        XCTAssertEqual(cells(out, "/memory", "reg"),
                       [0x8, 0x0500_0000, 0x1, 0, 0x8, 0x0422_0000, 0, 0x59_c000])
    }

    func testAnADTWithoutSegmentsChangesNothing() {
        let out = prepared(adt(segments: false))
        XCTAssertFalse(exists(out, "/reserved-memory/asc-firmware@800b0c000"))
        XCTAssertEqual(cells(out, "/soc/isp@22a000000", "memory-region"), [0x3a])
    }

    // MARK: - the manifests

    /// The signed statements of what this boot was allowed to be. The ADT gives
    /// an address and a length; the bytes are in iBoot's own region above the
    /// top of usable RAM, so they arrive through the environment.
    func testTheManifestsAreCopiedFromWhereTheADTPointsAtThem() {
        let out = prepared(adt())
        TreeFixtures.withTree(out) { fdt in
            let sep = fdt.node(atPath: "/soc/sep@242400000")!
            let lpol = fdt.property(sep, "local-policy-manifest")
            let ibot = fdt.property(sep, "iboot-manifest")
            XCTAssertEqual(lpol?.length, 2895)
            XCTAssertEqual(ibot?.length, 5445)
            XCTAssertEqual(lpol?.bytes.first, 0xa1)
            XCTAssertEqual(ibot?.bytes.first, 0xb2)
        }
    }

    /// A host, or any machine where that memory cannot be read: the property is
    /// left out rather than written short or invented.
    func testWithoutAReadableSourceTheManifestsAreLeftOut() {
        let out = TreeFixtures.edit(tree()) { b in
            adt().withADT { a in
                XCTAssertTrue(FDTCoprocessor.reserveSEPFirmware(&b, adt: a,
                                                                environment: NoEnvironment()))
            }
        }
        TreeFixtures.withTree(out) { fdt in
            let sep = fdt.node(atPath: "/soc/sep@242400000")!
            XCTAssertNil(fdt.property(sep, "local-policy-manifest"))
            XCTAssertNil(fdt.property(sep, "iboot-manifest"))
            // the firmware region still lands: it needs no physical read
            XCTAssertNotNil(fdt.property(sep, "memory-region"))
        }
    }

    /// A length that cannot be right is not copied: the tree has 96 KB of room
    /// and a bad read would eat it.
    func testAnAbsurdManifestLengthIsRefused() {
        let adt = self.adt()
        adt.child("chosen").child("boot-object-manifests")
            .bytes("ibot", le64(Manifests.ibot) + le64(8 * 1024 * 1024))
        let out = TreeFixtures.edit(tree()) { b in
            adt.withADT { a in
                XCTAssertTrue(FDTCoprocessor.reserveSEPFirmware(&b, adt: a, environment: manifests))
            }
        }
        TreeFixtures.withTree(out) { fdt in
            XCTAssertNil(fdt.property(fdt.node(atPath: "/soc/sep@242400000")!, "iboot-manifest"))
        }
    }
}

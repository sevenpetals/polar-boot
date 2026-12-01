// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// The display carveouts: the one fixup whose answer is half in Apple's tree
/// and half in a live IOMMU. The physical side is testable here; the IOVA side
/// is replayed from a recorded environment, which is as close as a host gets to
/// a DART — and the point of recording it is that a question nobody recorded
/// shows up as a missing `iommu-addresses` rather than as a plausible wrong one.
final class FDTDisplayTests: XCTestCase {
    private static let dcpDART: UInt64 = 0x2_3130_c000
    private static let dispDART: UInt64 = 0x2_3130_4000
    private static let regions: [(String, UInt64, UInt64)] = [
        ("region-id-50", 0x9_e644_c000, 0x30_0000),      // dcp_data
        ("region-id-57", 0x9_e544_c000, 0x100_0000),     // region57
        ("region-id-94", 0x9_e544_8000, 0x4000),         // region94
        ("region-id-95", 0x9_e538_8000, 0xc_0000),       // region95
    ]
    private static let vram: (UInt64, UInt64) = (0x9_e262_c000, 0x2d5_c000)

    private func le64(_ v: UInt64) -> [UInt8] { (0..<8).map { UInt8((v >> (UInt64($0) * 8)) & 0xff) } }

    private func adt(vram hasVRAM: Bool = true) -> SyntheticADT {
        let root = SyntheticADT("device-tree")
        let map = root.child("chosen").child("carveout-memory-map")
        for (name, address, size) in Self.regions {
            map.bytes(name, le64(address) + le64(size))
        }
        if hasVRAM {
            root.child("vram").bytes("reg", le64(Self.vram.0) + le64(Self.vram.1))
        }
        return root
    }

    /// The shape of the carried tree: two IOMMUs, the display DART disabled,
    /// dcp disabled, and the three devices pointing at their streams.
    private func tree() -> [UInt8] {
        TreeFixtures.edit(TreeFixtures.emptyTree()) { b in
            let root = b.root
            XCTAssertTrue(b.setU32(root, FDT.buf("#address-cells"), 2))
            XCTAssertTrue(b.setU32(root, FDT.buf("#size-cells"), 2))
            XCTAssertTrue(b.setString(root, FDT.buf("compatible"), "apple,t8103"))
            let reserved = b.addSubnode(root, named: FDT.buf("reserved-memory"))!
            XCTAssertTrue(b.setU32(reserved, FDT.buf("#address-cells"), 2))
            XCTAssertTrue(b.setU32(reserved, FDT.buf("#size-cells"), 2))
            b.release(reserved)

            let soc = b.addSubnode(root, named: FDT.buf("soc"))!
            XCTAssertTrue(b.setU32(soc, FDT.buf("#address-cells"), 2))
            XCTAssertTrue(b.setU32(soc, FDT.buf("#size-cells"), 2))
            var phandles: [String: UInt32] = [:]
            for (name, base) in [("iommu@23130c000", Self.dcpDART),
                                 ("iommu@231304000", Self.dispDART)] {
                let node = Array(name.utf8).withUnsafeBufferPointer { b.addSubnode(soc, named: $0) }!
                XCTAssertTrue(b.setRegPair(node, FDT.buf("reg"), address: base, size: 0x4000,
                                           cells: (2, 2)))
                XCTAssertTrue(b.setString(node, FDT.buf("status"), "disabled"))
                phandles[name] = b.phandleOrAssign(node)!
                b.release(node)
            }
            let dcp = b.addSubnode(soc, named: FDT.buf("dcp@231c00000"))!
            XCTAssertTrue(b.setString(dcp, FDT.buf("status"), "disabled"))
            XCTAssertTrue(b.setU32(dcp, FDT.buf("iommus"), phandles["iommu@23130c000"]!))
            XCTAssertTrue(b.appendU32(dcp, FDT.buf("iommus"), 0))
            let piodma = b.addSubnode(dcp, named: FDT.buf("piodma"))!
            XCTAssertTrue(b.setU32(piodma, FDT.buf("iommus"), phandles["iommu@231304000"]!))
            XCTAssertTrue(b.appendU32(piodma, FDT.buf("iommus"), 4))
            b.release(piodma)
            b.release(dcp)
            let disp = b.addSubnode(soc, named: FDT.buf("display-subsystem"))!
            XCTAssertTrue(b.setU32(disp, FDT.buf("iommus"), phandles["iommu@231304000"]!))
            XCTAssertTrue(b.appendU32(disp, FDT.buf("iommus"), 0))
            b.release(disp)
            b.release(soc)

            let aliases = b.addSubnode(root, named: FDT.buf("aliases"))!
            XCTAssertTrue(b.setString(aliases, FDT.buf("dcp"), "/soc/dcp@231c00000"))
            XCTAssertTrue(b.setString(aliases, FDT.buf("disp0"), "/soc/display-subsystem"))
            XCTAssertTrue(b.setString(aliases, FDT.buf("disp0_piodma"), "/soc/dcp@231c00000/piodma"))
            b.releaseAll()
        }
    }

    /// What m1n1 found on the real machine, replayed: every mapping keyed by
    /// (IOMMU, stream, physical address).
    private struct Recorded: MachineEnvironment {
        var mappings: [String: UInt64] = [:]
        var asked: Int = 0
        func iommuAddress(iommu: UInt64, stream: Int, paddr: UInt64, size: UInt64) -> UInt64? {
            mappings["\(iommu)/\(stream)/\(paddr)"]
        }
        func register32(at address: UInt64) -> UInt32? { nil }
        func bytes(at address: UInt64, count: Int) -> UnsafeBufferPointer<UInt8>? { nil }
        func writableMemory(at address: UInt64, count: Int) -> UnsafeMutableRawPointer? { nil }
        func powerOn(_ device: StaticString) -> Bool { false }
        func note(_ message: StaticString) {}
        func warn(_ message: StaticString) {}
    }

    private func recorded() -> Recorded {
        var r = Recorded()
        func add(_ iommu: UInt64, _ stream: Int, _ paddr: UInt64, _ iova: UInt64) {
            r.mappings["\(iommu)/\(stream)/\(paddr)"] = iova
        }
        // the values m1n1 read on the MacBook Air this fixture came from
        add(Self.dcpDART, 0, 0x9_e644_c000, 0x0)             // dcp_data
        add(Self.dcpDART, 0, 0x9_e544_c000, 0x30_0000)       // region57
        add(Self.dcpDART, 0, 0x9_e544_8000, 0x132_0000)      // region94
        add(Self.dispDART, 0, 0x9_e544_8000, 0x132_0000)
        add(Self.dcpDART, 0, 0x9_e538_8000, 0x132_4000)      // region95
        add(Self.dispDART, 4, 0x9_e538_8000, 0x132_4000)
        add(Self.dcpDART, 0, 0x9_e262_c000, 0x13e_4000)      // framebuffer
        add(Self.dispDART, 0, 0x9_e262_c000, 0x13e_4000)
        return r
    }

    private func prepared<E: MachineEnvironment>(_ adt: SyntheticADT, _ environment: E) -> [UInt8] {
        TreeFixtures.edit(tree(), extra: 32768) { b in
            adt.withADT { XCTAssertTrue(FDTDisplay.setCarveouts(&b, adt: $0, environment: environment)) }
        }
    }

    private func cells(_ tree: [UInt8], _ path: StaticString, _ name: StaticString) -> [UInt32] {
        TreeFixtures.withTree(tree) { fdt in
            guard let node = fdt.node(atPath: path), let p = fdt.property(node, name) else { return [] }
            var out: [UInt32] = []
            var i = 0
            while let v = p.u32(at: i) { out.append(v); i += 1 }
            return out
        }
    }

    private func text(_ tree: [UInt8], _ path: StaticString, _ name: StaticString) -> String? {
        TreeFixtures.withTree(tree) { fdt in
            guard let node = fdt.node(atPath: path), let p = fdt.property(node, name) else { return nil }
            return String(decoding: p.bytes, as: UTF8.self)
        }
    }

    private func phandle(_ tree: [UInt8], _ path: StaticString) -> UInt32? {
        TreeFixtures.withTree(tree) { fdt in
            guard let node = fdt.node(atPath: path) else { return nil }
            return fdt.property(node, "phandle")?.u32
        }
    }

    func testEveryCarveoutBecomesAReservedRegion() {
        let out = prepared(adt(), recorded())
        for (path, address, size) in [("/reserved-memory/dcp_data@9e644c000", 0x9, 0xe644c000),
                                      ("/reserved-memory/region57@9e544c000", 0x9, 0xe544c000),
                                      ("/reserved-memory/region94@9e5448000", 0x9, 0xe5448000),
                                      ("/reserved-memory/region95@9e5388000", 0x9, 0xe5388000)]
                as [(StaticString, UInt32, UInt32)] {
            XCTAssertEqual(Array(cells(out, path, "reg").prefix(2)), [address, size], "\(path)")
            XCTAssertEqual(text(out, path, "compatible"), "apple,asc-mem\0")
            XCTAssertNotNil(cells(out, path, "reg").first)
        }
        // the framebuffer is the one that is not `apple,asc-mem`
        XCTAssertEqual(text(out, "/reserved-memory/framebuffer@9e262c000", "compatible"),
                       "framebuffer\0")
    }

    func testTheMappingsNameTheDeviceAndTheAddressItSees() {
        let out = prepared(adt(), recorded())
        let dcp = phandle(out, "/soc/dcp@231c00000")!
        let disp = phandle(out, "/soc/display-subsystem")!
        let piodma = phandle(out, "/soc/dcp@231c00000/piodma")!
        // <device, iova(2), size(2)> per mapping, in the order the table lists
        XCTAssertEqual(cells(out, "/reserved-memory/dcp_data@9e644c000", "iommu-addresses"),
                       [dcp, 0, 0, 0, 0x30_0000])
        XCTAssertEqual(cells(out, "/reserved-memory/region94@9e5448000", "iommu-addresses"),
                       [dcp, 0, 0x132_0000, 0, 0x4000, disp, 0, 0x132_0000, 0, 0x4000])
        XCTAssertEqual(cells(out, "/reserved-memory/region95@9e5388000", "iommu-addresses"),
                       [dcp, 0, 0x132_4000, 0, 0xc_0000, piodma, 0, 0x132_4000, 0, 0xc_0000])
        XCTAssertEqual(cells(out, "/reserved-memory/framebuffer@9e262c000", "iommu-addresses"),
                       [dcp, 0, 0x13e_4000, 0, 0x2d5_c000, disp, 0, 0x13e_4000, 0, 0x2d5_c000])
    }

    func testEachDeviceIsPointedAtTheRegionsItCanSee() {
        let out = prepared(adt(), recorded())
        XCTAssertEqual(cells(out, "dcp", "memory-region").count, 5)
        XCTAssertEqual(text(out, "dcp", "memory-region-names"),
                       "dcp_data\0region57\0region94\0region95\0framebuffer\0")
        XCTAssertEqual(text(out, "disp0", "memory-region-names"), "region94\0framebuffer\0")
        XCTAssertEqual(text(out, "disp0_piodma", "memory-region-names"), "region95\0")
        // and the region a device is pointed at is the one it was given a
        // mapping for
        XCTAssertEqual(cells(out, "disp0", "memory-region"),
                       [phandle(out, "/reserved-memory/region94@9e5448000")!,
                        phandle(out, "/reserved-memory/framebuffer@9e262c000")!])
    }

    /// Both come disabled so that a loader which resets the display DART cannot
    /// kill the scanout. We do not reset it, so the kernel may have it.
    func testTheDisplayDARTAndTheControllerAreEnabled() {
        let out = prepared(adt(), recorded())
        XCTAssertEqual(text(out, "/soc/iommu@231304000", "status"), "okay\0")
        XCTAssertEqual(text(out, "dcp", "status"), "okay\0")
        // the dcp's own DART was not disabled and is not our business
        XCTAssertEqual(text(out, "/soc/iommu@23130c000", "status"), "disabled\0")
    }

    /// A host, or a machine where the walk finds nothing: the region is still
    /// reserved and still linked, it just has no `iommu-addresses`. Better than
    /// an invented one.
    func testWithoutALiveIOMMUTheRegionsAreStillReserved() {
        let out = prepared(adt(), NoEnvironment())
        XCTAssertEqual(Array(cells(out, "/reserved-memory/region94@9e5448000", "reg").prefix(2)),
                       [0x9, 0xe5448000])
        XCTAssertTrue(cells(out, "/reserved-memory/region94@9e5448000", "iommu-addresses").isEmpty)
        XCTAssertEqual(cells(out, "dcp", "memory-region").count, 5)
        XCTAssertEqual(text(out, "dcp", "status"), "okay\0")
    }

    func testAMachineWithNoVRAMNodeKeepsTheRest() {
        let out = prepared(adt(vram: false), recorded())
        XCTAssertTrue(cells(out, "/reserved-memory/framebuffer@9e262c000", "reg").isEmpty)
        XCTAssertEqual(cells(out, "dcp", "memory-region").count, 4)
        XCTAssertEqual(text(out, "dcp", "memory-region-names"),
                       "dcp_data\0region57\0region94\0region95\0")
    }

    /// The `iommus` property is how a fixup finds the DART at all, so it is
    /// worth checking that the pair is read the right way round.
    func testTheIOMMUAndStreamComeOutOfTheDevicesIommusProperty() {
        TreeFixtures.withTree(tree()) { fdt in
            let dcp = FDTDisplay.iommu(fdt, of: "dcp")
            XCTAssertEqual(dcp?.0, Self.dcpDART)
            XCTAssertEqual(dcp?.1, 0)
            let piodma = FDTDisplay.iommu(fdt, of: "disp0_piodma")
            XCTAssertEqual(piodma?.0, Self.dispDART)
            XCTAssertEqual(piodma?.1, 4, "the second cell is the stream, not another phandle")
        }
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// The three regions the GPU shares with its firmware: filled in from Apple's
/// tree, and — because they sit above the top of usable RAM — put back into
/// `/memory` by the fixup that runs after. That second half is the reason the
/// order in `DeviceTreePreparation` matters, so it is worth asserting and not
/// just reading.
final class FDTGPUTests: XCTestCase {
    private static let handoff: UInt64 = 0x9_fff7_0000
    private static let pagetables: UInt64 = 0x9_fff7_8000
    private static let ttbs: UInt64 = 0x9_fffb_8000

    private func adt(gpu: Bool = true) -> SyntheticADT {
        let root = SyntheticADT("device-tree")
        guard gpu else { return root }
        let sgx = root.child("arm-io").child("sgx")
        func pair(_ name: String, _ base: UInt64, _ size: UInt64) {
            sgx.bytes(name + "-base", le64(base))
            sgx.bytes(name + "-size", le64(size))
        }
        pair("gfx-handoff", Self.handoff, 0x4000)
        pair("gfx-shared-region", Self.pagetables, 0x4_0000)
        pair("gpu-region", Self.ttbs, 0x4000)
        return root
    }

    private func le64(_ v: UInt64) -> [UInt8] {
        (0..<8).map { UInt8((v >> (UInt64($0) * 8)) & 0xff) }
    }

    /// The shape the carried tree has: three regions, no reg worth anything.
    private func tree() -> [UInt8] {
        TreeFixtures.edit(TreeFixtures.emptyTree()) { b in
            let root = b.root
            XCTAssertTrue(b.setU32(root, FDT.buf("#address-cells"), 2))
            XCTAssertTrue(b.setU32(root, FDT.buf("#size-cells"), 2))
            let memory = b.addSubnode(root, named: FDT.buf("memory@800000000"))!
            XCTAssertTrue(b.setString(memory, FDT.buf("device_type"), "memory"))
            XCTAssertTrue(b.setRegPair(memory, FDT.buf("reg"), address: 0, size: 0, cells: (2, 2)))
            b.release(memory)
            let reserved = b.addSubnode(root, named: FDT.buf("reserved-memory"))!
            XCTAssertTrue(b.setU32(reserved, FDT.buf("#address-cells"), 2))
            XCTAssertTrue(b.setU32(reserved, FDT.buf("#size-cells"), 2))
            for name in ["uat-handoff", "uat-pagetables", "uat-ttbs"] {
                let node = Array(name.utf8).withUnsafeBufferPointer {
                    b.addSubnode(reserved, named: $0)
                }!
                XCTAssertTrue(b.setRegPair(node, FDT.buf("reg"), address: 0, size: 0, cells: (2, 2)))
                b.release(node)
            }
            b.releaseAll()
        }
    }

    private func reg(_ bytes: [UInt8], _ path: StaticString) -> [UInt64] {
        TreeFixtures.withTree(bytes) { fdt in
            guard let node = fdt.node(atPath: path), let p = fdt.property(node, "reg") else { return [] }
            var out: [UInt64] = []
            var i = 0
            while let v = p.cells(2, at: i * 2) { out.append(v); i += 1 }
            return out
        }
    }

    private func status(_ bytes: [UInt8], _ path: StaticString) -> String? {
        TreeFixtures.withTree(bytes) { fdt in
            guard let node = fdt.node(atPath: path),
                  let p = fdt.property(node, "status") else { return nil }
            return String(decoding: p.string, as: UTF8.self)
        }
    }

    func testTheRegionsComeOutOfTheADT() {
        let out = TreeFixtures.edit(tree()) { b in
            adt().withADT { XCTAssertTrue(FDTGPU.setSharedRegions(&b, adt: $0)) }
        }
        XCTAssertEqual(reg(out, "/reserved-memory/uat-handoff"), [Self.handoff, 0x4000])
        XCTAssertEqual(reg(out, "/reserved-memory/uat-pagetables"), [Self.pagetables, 0x4_0000])
        XCTAssertEqual(reg(out, "/reserved-memory/uat-ttbs"), [Self.ttbs, 0x4000])
        XCTAssertEqual(status(out, "/reserved-memory/uat-handoff"), "okay")
    }

    func testAMachineWithoutAnSGXNodeIsNotAFailure() {
        let out = TreeFixtures.edit(tree()) { b in
            adt(gpu: false).withADT { XCTAssertTrue(FDTGPU.setSharedRegions(&b, adt: $0)) }
        }
        XCTAssertEqual(reg(out, "/reserved-memory/uat-handoff"), [0, 0])
        XCTAssertNil(status(out, "/reserved-memory/uat-handoff"))
    }

    /// Filling the regions in is what gets them into `/memory`, and only in
    /// that order: `FDTMemory` reads what is there when it runs.
    func testTheRegionsReachMemoryThroughTheUsableSpan() {
        let out = TreeFixtures.edit(tree()) { b in
            adt().withADT { XCTAssertTrue(FDTGPU.setSharedRegions(&b, adt: $0)) }
            XCTAssertEqual(FDTMemory.setUsableRAM(&b, base: 0x8_0000_0000, size: 0x1_0000_0000,
                                                  pageSize: 16 * 1024), .ok)
        }
        // Last child first: a subnode is added before the parent's existing
        // children, as libfdt does it, so the three come back in the reverse of
        // the order the fixture created them.
        XCTAssertEqual(reg(out, "/memory"),
                       [0x8_0000_0000, 0x1_0000_0000,
                        Self.ttbs, 0x4000, Self.pagetables, 0x4_0000, Self.handoff, 0x4000])
    }

    // MARK: - the operating points

    /// The real states out of this MacBook Air's ADT: (frequency, millivolts).
    private static let states: [(UInt32, UInt32)] = [
        (0, 400), (396_000_000, 600), (528_000_000, 634), (720_000_000, 671),
        (924_000_000, 759), (1_128_000_000, 850), (1_278_000_000, 918),
    ]
    private func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (UInt32($0) * 8)) & 0xff) } }

    private func perfADT(chip: UInt32 = 0x8103, count: Int = 7) -> SyntheticADT {
        let root = SyntheticADT("device-tree")
        root.child("chosen").bytes("chip-id", le32(chip))
        let sgx = root.child("arm-io").child("sgx")
        sgx.bytes("perf-state-count", le32(UInt32(count)))
        sgx.bytes("perf-state-table-count", le32(1))
        var raw: [UInt8] = []
        for (frequency, volt) in Self.states.prefix(count) { raw += le32(frequency) + le32(volt) }
        sgx.bytes("perf-states", raw)
        return root
    }

    /// The tree's own table: the right shape, the wrong numbers.
    private func perfTree(compatible: String = "apple,agx-t8103", points: Int = 7) -> [UInt8] {
        TreeFixtures.edit(TreeFixtures.emptyTree()) { b in
            let root = b.root
            let aliases = b.addSubnode(root, named: FDT.buf("aliases"))!
            XCTAssertTrue(b.setString(aliases, FDT.buf("gpu"), "/soc/gpu@206400000"))
            b.release(aliases)
            let table = b.addSubnode(root, named: FDT.buf("opp-table-gpu"))!
            XCTAssertTrue(b.setString(table, FDT.buf("compatible"), "operating-points-v2"))
            let phandle = b.phandleOrAssign(table)!
            for i in 0..<points {
                var name = NameBuffer("opp")
                name.appendDecimal(UInt64(i))
                let opp = name.withBuffer { b.addSubnode(table, named: $0) }!
                XCTAssertTrue(b.setU64(opp, FDT.buf("opp-hz"), 0xdead))
                XCTAssertTrue(b.setU32(opp, FDT.buf("opp-microvolt"), 0xbeef))
                XCTAssertTrue(b.setU32(opp, FDT.buf("opp-microwatt"), 0xf00d))
                b.release(opp)
            }
            b.release(table)
            let soc = b.addSubnode(root, named: FDT.buf("soc"))!
            let gpu = b.addSubnode(soc, named: FDT.buf("gpu@206400000"))!
            XCTAssertTrue(Array(compatible.utf8).withUnsafeBufferPointer {
                b.setString(gpu, FDT.buf("compatible"), $0)
            })
            XCTAssertTrue(b.setU32(gpu, FDT.buf("operating-points-v2"), phandle))
            b.releaseAll()
        }
    }

    private func opp(_ tree: [UInt8], _ index: Int) -> (UInt64, UInt32, UInt32)? {
        TreeFixtures.withTree(tree) { fdt in
            guard let table = fdt.node(atPath: "/opp-table-gpu") else { return nil }
            var k = 0
            var found: FDT.Node? = nil
            fdt.forEachChild(table) { child in
                if k == index { found = child; return false }
                k += 1
                return true
            }
            guard let node = found,
                  let hz = fdt.property(node, "opp-hz")?.cells(2, at: 0),
                  let volt = fdt.property(node, "opp-microvolt")?.u32,
                  let watt = fdt.property(node, "opp-microwatt")?.u32 else { return nil }
            return (hz, volt, watt)
        }
    }

    /// The numbers m1n1 wrote on this machine, which are also `volt * 1000` and
    /// `volt * scale * 100`.
    func testEachOperatingPointGetsThisPartsVoltageAndPower() {
        let out = TreeFixtures.edit(perfTree()) { b in
            perfADT().withADT { XCTAssertTrue(FDTGPU.setPerformanceStates(&b, adt: $0)) }
        }
        let wanted: [(UInt64, UInt32, UInt32)] = [
            (0, 400_000, 0),
            (396_000_000, 600_000, 3_780_000),
            (528_000_000, 634_000, 5_072_000),
            (720_000_000, 671_000, 7_246_800),
            (924_000_000, 759_000, 11_385_000),
            (1_128_000_000, 850_000, 16_830_000),
            (1_278_000_000, 918_000, 19_278_000),
        ]
        for (i, expected) in wanted.enumerated() {
            guard let got = opp(out, i) else { return XCTFail("no opp\(i)") }
            XCTAssertEqual(got.0, expected.0, "opp\(i) hz")
            XCTAssertEqual(got.1, expected.1, "opp\(i) microvolt")
            XCTAssertEqual(got.2, expected.2, "opp\(i) microwatt")
        }
    }

    /// The upstream binding has no such properties and m1n1 leaves such a tree
    /// alone.
    func testAnUpstreamGPUNodeIsLeftAlone() {
        let out = TreeFixtures.edit(perfTree(compatible: "apple,t8103-gpu")) { b in
            perfADT().withADT { XCTAssertTrue(FDTGPU.setPerformanceStates(&b, adt: $0)) }
        }
        XCTAssertEqual(opp(out, 1)?.1, 0xbeef)
    }

    /// Another chip's power model is a different function with floating point
    /// in it, and is not ported.
    func testAnotherChipIsLeftAlone() {
        let out = TreeFixtures.edit(perfTree()) { b in
            perfADT(chip: 0x6000).withADT { XCTAssertTrue(FDTGPU.setPerformanceStates(&b, adt: $0)) }
        }
        XCTAssertEqual(opp(out, 1)?.1, 0xbeef)
    }

    /// A table that does not have one point per state does not describe this
    /// machine, and half-updating it would be worse than leaving it.
    func testATableThatDoesNotMatchTheMachineIsRefused() {
        var fewer = false
        _ = TreeFixtures.edit(perfTree(points: 5)) { b in
            perfADT().withADT { fewer = FDTGPU.setPerformanceStates(&b, adt: $0) }
        }
        XCTAssertFalse(fewer, "five points for seven states")
        var more = false
        _ = TreeFixtures.edit(perfTree(points: 9)) { b in
            perfADT().withADT { more = FDTGPU.setPerformanceStates(&b, adt: $0) }
        }
        XCTAssertFalse(more, "nine points for seven states")
    }

    /// m1n1 only has a scale table for exactly seven states on this chip.
    func testAnUnexpectedNumberOfStatesIsRefused() {
        var ok = true
        _ = TreeFixtures.edit(perfTree(points: 6)) { b in
            perfADT(count: 6).withADT { ok = FDTGPU.setPerformanceStates(&b, adt: $0) }
        }
        XCTAssertFalse(ok)
    }

    // MARK: - the init data's three sizes

    /// The tree the AGX driver reads these from: a `gpu` alias and the three
    /// reserved regions m1n1 gives up on if they are missing.
    private func sizeTree(regions: Bool = true) -> [UInt8] {
        TreeFixtures.edit(TreeFixtures.emptyTree()) { b in
            let root = b.root
            let aliases = b.addSubnode(root, named: FDT.buf("aliases"))!
            XCTAssertTrue(b.setString(aliases, FDT.buf("gpu"), "/soc/gpu@206400000"))
            b.release(aliases)
            let reserved = b.addSubnode(root, named: FDT.buf("reserved-memory"))!
            if regions {
                for name in ["hw-cal-a", "hw-cal-b", "globals"] {
                    let node = Array(name.utf8).withUnsafeBufferPointer {
                        b.addSubnode(reserved, named: $0)
                    }!
                    XCTAssertTrue(b.setString(node, FDT.buf("status"), "disabled"))
                    b.release(node)
                }
            }
            b.release(reserved)
            let soc = b.addSubnode(root, named: FDT.buf("soc"))!
            let gpu = b.addSubnode(soc, named: FDT.buf("gpu@206400000"))!
            b.release(gpu)
            b.release(soc)
            b.releaseAll()
        }
    }

    private func sizeADT(firmware: String = "iBoot-8422.141.2") -> SyntheticADT {
        let root = SyntheticADT("device-tree")
        root.child("chosen").string("firmware-version", firmware, padTo: 256)
        return root
    }

    private func u32(_ tree: [UInt8], _ path: StaticString, _ name: StaticString) -> UInt32? {
        TreeFixtures.withTree(tree) { fdt in
            guard let node = fdt.node(atPath: path) else { return nil }
            return fdt.property(node, name)?.u32
        }
    }

    /// The three numbers themselves. They are `mem::size_of` of Rust structs in
    /// m1n1 and appear nowhere as literals — ours come out of the layout table
    /// that `Tools/gpu_initdata_layout.py` generates from m1n1's `construct`
    /// model of the same structs, where 86 version gates decide them. Every one
    /// of those gates is upstream of these totals, so agreeing with the tree
    /// m1n1 wrote on this machine is a checksum on the whole layout, which is
    /// the thing Stage E is actually about.
    func testTheThreeSizesAreTheOnesM1n1Wrote() {
        XCTAssertEqual(HWDataALayout.size, 0x421c)
        XCTAssertEqual(HWDataBLayout.size, 0x1884)
        XCTAssertEqual(GlobalsLayout.size, 0x12394)
    }

    /// And the carvings they imply, which is how the three reach `/memory`:
    /// m1n1 allocates `ALIGN_UP(size, 16K)` for each.
    func testTheCarvingsAreTheSizesRoundedUp() {
        func aligned(_ size: Int) -> UInt64 {
            TopOfMemory.align(UInt64(size))
        }
        XCTAssertEqual(aligned(HWDataALayout.size), 0x8000)
        XCTAssertEqual(aligned(HWDataBLayout.size), 0x4000)
        XCTAssertEqual(aligned(GlobalsLayout.size), 0x14000)
    }

    func testTheSizesAreWrittenOnTheGPUNode() {
        let out = TreeFixtures.edit(sizeTree()) { b in
            sizeADT().withADT { XCTAssertTrue(FDTGPU.setInitDataSizes(&b, adt: $0)) }
        }
        XCTAssertEqual(u32(out, "/soc/gpu@206400000", "debug,hw-cal-a-size"), 0x421c)
        XCTAssertEqual(u32(out, "/soc/gpu@206400000", "debug,hw-cal-b-size"), 0x1884)
        XCTAssertEqual(u32(out, "/soc/gpu@206400000", "debug,globals-size"), 0x12394)
    }

    /// The layout is per firmware version and only 13.5's is generated. A
    /// machine on another one gets nothing, rather than three plausible lies
    /// that would send the driver reading past the end of a buffer.
    func testAnotherFirmwareGetsNoSizes() {
        let out = TreeFixtures.edit(sizeTree()) { b in
            // iBoot-7459.101.2 is 12.3, whose layout this table is not.
            sizeADT(firmware: "iBoot-7459.101.2").withADT {
                XCTAssertTrue(FDTGPU.setInitDataSizes(&b, adt: $0))
            }
        }
        XCTAssertNil(u32(out, "/soc/gpu@206400000", "debug,hw-cal-a-size"))
    }

    /// m1n1 gives up quietly on a tree too old to have the regions ("Old dts"),
    /// and so do we: sizes for regions that are not there describe nothing.
    func testATreeWithoutTheRegionsGetsNoSizes() {
        let out = TreeFixtures.edit(sizeTree(regions: false)) { b in
            sizeADT().withADT { XCTAssertTrue(FDTGPU.setInitDataSizes(&b, adt: $0)) }
        }
        XCTAssertNil(u32(out, "/soc/gpu@206400000", "debug,globals-size"))
    }
}

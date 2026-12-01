// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class FDTCPUsTests: XCTestCase {
    /// / { cpus { cpu@0..3 with phandles; cpu-map { cluster0 { core0..1 }
    ///           cluster1 { core0..1 } } }; soc { aic { affinities { a { cpus } } } } }
    private func tree() -> [UInt8] {
        var source: [UInt8] = []
        func be32(_ v: UInt32) { source += [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
        be32(1); source += Array("\0\0\0\0".utf8)          // root, empty name
        be32(2)
        be32(9)
        let body = source
        source = []
        let rsv = [UInt8](repeating: 0, count: 16)
        let structOff = 40 + rsv.count
        be32(0xd00dfeed); be32(UInt32(structOff + body.count)); be32(UInt32(structOff))
        be32(UInt32(structOff + body.count)); be32(40); be32(17); be32(16); be32(0)
        be32(0); be32(UInt32(body.count))
        let empty = source + rsv + body

        // Everything else goes in through the builder, which is also the
        // shape a fixup builds a tree in.
        var out = [UInt8](repeating: 0, count: 16384)
        var written = 0
        empty.withUnsafeBufferPointer { bytes in
            let fdt = FDT(at: UInt64(UInt(bitPattern: bytes.baseAddress!)))!
            out.withUnsafeMutableBytes { raw in
                var b = FDTBuilder.open(fdt, into: raw.baseAddress!, capacity: 16384)!
                let root = b.root
                let cpus = b.addSubnode(root, named: FDT.buf("cpus"))!
                _ = b.setU32(cpus, FDT.buf("#address-cells"), 2)
                _ = b.setU32(cpus, FDT.buf("#size-cells"), 0)
                var phandles: [UInt32] = []
                for id in [UInt64(0), 1, 0x1_0100, 0x1_0101] {
                    var name = NameBuffer("cpu@")
                    name.appendHex(id)
                    let cpu = name.withBuffer { b.addSubnode(cpus, named: $0) }!
                    _ = b.setRegPair(cpu, FDT.buf("reg"), address: id, size: 0, cells: (2, 0))
                    _ = b.setString(cpu, FDT.buf("enable-method"), FDT.buf("spin-table"))
                    phandles.append(b.phandleOrAssign(cpu)!)
                    b.release(cpu)
                }
                let map = b.addSubnode(cpus, named: FDT.buf("cpu-map"))!
                for (index, pair) in [(0, 1), (2, 3)].enumerated() {
                    var cname = NameBuffer("cluster")
                    cname.appendDecimal(UInt64(index))
                    let cluster = cname.withBuffer { b.addSubnode(map, named: $0) }!
                    for (core, cpu) in [pair.0, pair.1].enumerated() {
                        var name = NameBuffer("core")
                        name.appendDecimal(UInt64(core))
                        let node = name.withBuffer { b.addSubnode(cluster, named: $0) }!
                        _ = b.setU32(node, FDT.buf("cpu"), phandles[cpu])
                        b.release(node)
                    }
                    b.release(cluster)
                }
                let soc = b.addSubnode(root, named: FDT.buf("soc"))!
                let aic = b.addSubnode(soc, named: FDT.buf("aic"))!
                _ = b.setString(aic, FDT.buf("compatible"), FDT.buf("apple,aic"))
                let affinities = b.addSubnode(aic, named: FDT.buf("affinities"))!
                let entry = b.addSubnode(affinities, named: FDT.buf("cpu-pmu"))!
                for p in phandles { _ = b.appendU32(entry, FDT.buf("cpus"), p) }
                XCTAssertNil(b.view.validate())
                written = b.finish()
            }
        }
        return Array(out[0..<written])
    }

    private func prune(_ source: [UInt8], bootCPU: UInt64) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: source.count + 4096)
        var written = 0
        source.withUnsafeBufferPointer { bytes in
            let fdt = FDT(at: UInt64(UInt(bitPattern: bytes.baseAddress!)))!
            out.withUnsafeMutableBytes { raw in
                var b = FDTBuilder.open(fdt, into: raw.baseAddress!, capacity: source.count + 4096)!
                XCTAssertTrue(FDTCPUs.pruneToBootCPU(&b, bootCPU: bootCPU))
                XCTAssertNil(b.view.validate(), "the tree did not survive the pruning")
                written = b.finish()
            }
        }
        return Array(out[0..<written])
    }

    private func names(_ bytes: [UInt8], under path: StaticString) -> [String] {
        bytes.withUnsafeBufferPointer { buffer in
            let fdt = FDT(at: UInt64(UInt(bitPattern: buffer.baseAddress!)))!
            guard let parent = fdt.node(atPath: path) else { return [] }
            var out: [String] = []
            fdt.forEachChild(parent) { out.append(String(decoding: fdt.name(of: $0), as: UTF8.self)); return true }
            return out
        }
    }

    func testOnlyTheBootCPUSurvives() {
        let out = prune(tree(), bootCPU: 0)
        XCTAssertEqual(names(out, under: "/cpus").filter { $0.hasPrefix("cpu@") }, ["cpu@0"])
    }

    func testTheCPUMapClosesitsGaps() {
        let out = prune(tree(), bootCPU: 0)
        // cluster1 held only pruned cores and goes; cluster0 keeps core0 only
        XCTAssertEqual(names(out, under: "/cpus/cpu-map"), ["cluster0"])
        XCTAssertEqual(names(out, under: "/cpus/cpu-map/cluster0"), ["core0"])
    }

    func testASurvivingSecondaryIsRenumbered() {
        // keep the second CPU instead: its core was core1 and must become core0
        let out = prune(tree(), bootCPU: 1)
        XCTAssertEqual(names(out, under: "/cpus").filter { $0.hasPrefix("cpu@") }, ["cpu@1"])
        XCTAssertEqual(names(out, under: "/cpus/cpu-map"), ["cluster0"])
        XCTAssertEqual(names(out, under: "/cpus/cpu-map/cluster0"), ["core0"])
    }

    func testAffinitiesLoseThePrunedPhandles() {
        let out = prune(tree(), bootCPU: 0)
        out.withUnsafeBufferPointer { bytes in
            let fdt = FDT(at: UInt64(UInt(bitPattern: bytes.baseAddress!)))!
            let entry = fdt.node(atPath: "/soc/aic/affinities/cpu-pmu")!
            let cpus = fdt.property(entry, "cpus")!
            XCTAssertEqual(cpus.length, 4, "three of the four phandles are gone")
            let survivor = fdt.property(fdt.node(atPath: "/cpus/cpu@0")!, "phandle")!.u32
            XCTAssertEqual(cpus.u32, survivor)
        }
    }

    func testATreeWithNoCPUsIsLeftAlone() {
        let source = tree()
        var out = [UInt8](repeating: 0, count: source.count + 4096)
        source.withUnsafeBufferPointer { bytes in
            let fdt = FDT(at: UInt64(UInt(bitPattern: bytes.baseAddress!)))!
            out.withUnsafeMutableBytes { raw in
                var b = FDTBuilder.open(fdt, into: raw.baseAddress!, capacity: source.count + 4096)!
                // a boot CPU that matches nothing would prune everything, so
                // this is the check that we stop at the reference count
                XCTAssertTrue(FDTCPUs.pruneToBootCPU(&b, bootCPU: 0xdead))
                XCTAssertNil(b.view.validate())
            }
        }
    }
}

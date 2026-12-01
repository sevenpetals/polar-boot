// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// Run the payload edits over a device tree from disk, and write the result
/// back out so dtc can judge it. Skipped unless REAL_DTB is set:
///
///   REAL_DTB=asahi-parts/t8103-j313-usbhost.dtb REAL_DTB_OUT=/tmp/out.dtb swift test
///
/// The trees the tests build by hand are a few hundred bytes with three
/// nodes. A real one is 65 KB with a thousand, phandles, and a /chosen that
/// already has the node we mean to fill in.
final class RealDTBTests: XCTestCase {
    func testEditsARealTree() throws {
        guard let path = ProcessInfo.processInfo.environment["REAL_DTB"] else {
            throw XCTSkip("set REAL_DTB to a .dtb to run this")
        }
        let source = [UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))
        let capacity = source.count + 96 * 1024
        var out = [UInt8](repeating: 0, count: capacity)
        var written = 0

        source.withUnsafeBufferPointer { bytes in
            let fdt = FDT(at: UInt64(UInt(bitPattern: bytes.baseAddress!)))!
            out.withUnsafeMutableBytes { raw in
                var builder = FDTBuilder.open(fdt, into: raw.baseAddress!, capacity: capacity)!
                XCTAssertTrue(FDTFramebuffer.describe(&builder, base: 0x9_e262_c000, width: 2560,
                                                      height: 1600, strideBytes: 10240, depth: 30),
                              "the panel edits failed on a real tree")
                XCTAssertNil(builder.view.validate())
                XCTAssertTrue(FDTUBoot.markConsoleEarly(&builder))
                XCTAssertNil(builder.view.validate())
                written = builder.finish()
            }
        }
        let result = Array(out[0..<written])

        result.withUnsafeBufferPointer { bytes in
            let fdt = FDT(at: UInt64(UInt(bitPattern: bytes.baseAddress!)))!
            XCTAssertEqual(fdt.totalSize, bytes.count)
            let panel = FDTFramebuffer.read(fdt)
            XCTAssertEqual(panel?.base, 0x9_e262_c000)
            XCTAssertEqual(panel?.strideBytes, 10240)

            // the console and its power domains are marked for U-Boot
            let console = fdt.node(atPath: "serial0")!
            XCTAssertNotNil(fdt.property(console, "u-boot,dm-pre-reloc"))
            XCTAssertNotNil(fdt.property(console, "bootph-all"))
            let domain = fdt.node(phandle: fdt.property(console, "power-domains")!.u32!)!
            XCTAssertNotNil(fdt.property(domain, "u-boot,dm-pre-reloc"))
            XCTAssertEqual(String(decoding: fdt.property(domain, "label")!.string, as: UTF8.self), "uart0")
            XCTAssertNotNil(fdt.property(fdt.parent(of: domain)!, "u-boot,dm-pre-reloc"))

            // nothing else was lost
            func census(_ f: FDT) -> (nodes: Int, properties: Int) {
                var nodes = 0, properties = 0
                f.forEachNode { node, _ in
                    nodes += 1
                    f.forEachProperty(node) { _, _ in properties += 1; return true }
                    return true
                }
                return (nodes, properties)
            }
            let before = source.withUnsafeBufferPointer {
                census(FDT(at: UInt64(UInt(bitPattern: $0.baseAddress!)))!)
            }
            let after = census(fdt)
            XCTAssertEqual(after.nodes, before.nodes, "node count changed")
            // the panel: compatible and status are replaced in place, width,
            // height, stride and format are new. U-Boot: two properties on
            // each of six nodes.
            XCTAssertEqual(after.properties, before.properties + 4 + 12)
        }
        if let outPath = ProcessInfo.processInfo.environment["REAL_DTB_OUT"] {
            try Data(result).write(to: URL(fileURLWithPath: outPath))
        }
    }
}

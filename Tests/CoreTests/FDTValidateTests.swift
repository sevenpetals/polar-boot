// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class FDTValidateTests: XCTestCase {
    /// / { #address-cells; chosen { bootargs; framebuffer { compatible }; }; memory { }; }
    private func makeDTB() -> [UInt8] {
        var s: [UInt8] = []
        func be32(_ v: UInt32) { s += [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
        func name(_ n: String) { s += Array(n.utf8) + [0]; while s.count % 4 != 0 { s.append(0) } }
        var strings: [UInt8] = []
        var offsets: [String: UInt32] = [:]
        for w in ["#address-cells", "bootargs", "compatible", "phandle"] {
            offsets[w] = UInt32(strings.count); strings += Array(w.utf8) + [0]
        }
        be32(1); name("")
        be32(3); be32(4); be32(offsets["#address-cells"]!); be32(2)
        be32(1); name("chosen")
        be32(3); be32(4); be32(offsets["bootargs"]!); s += Array("old\0".utf8)
        be32(1); name("framebuffer")
        be32(3); be32(19); be32(offsets["compatible"]!); s += Array("simple-framebuffer\0".utf8)
        while s.count % 4 != 0 { s.append(0) }
        be32(2)
        be32(2)
        be32(1); name("memory")
        be32(2)
        be32(2)
        be32(9)
        let structBlock = s
        s = []
        let rsv = [UInt8](repeating: 0, count: 16)
        let structOff = 40 + rsv.count, stringsOff = 40 + rsv.count + structBlock.count
        be32(0xd00dfeed); be32(UInt32(stringsOff + strings.count)); be32(UInt32(structOff))
        be32(UInt32(stringsOff)); be32(40); be32(17); be32(16); be32(0)
        be32(UInt32(strings.count)); be32(UInt32(structBlock.count))
        return s + rsv + structBlock + strings
    }

    private func withFDT<T>(_ b: [UInt8], _ body: (FDT) -> T) -> T {
        b.withUnsafeBufferPointer { body(FDT(at: UInt64(UInt(bitPattern: $0.baseAddress!)))!) }
    }
    private func be32(_ b: inout [UInt8], _ at: Int, _ v: UInt32) {
        b[at] = UInt8(v >> 24); b[at+1] = UInt8((v >> 16) & 0xff)
        b[at+2] = UInt8((v >> 8) & 0xff); b[at+3] = UInt8(v & 0xff)
    }

    func testAGoodTreePasses() {
        XCTAssertNil(withFDT(makeDTB()) { $0.validate() })
    }

    func testSizesThatDoNotFit() {
        var b = makeDTB()
        // size_dt_strings past the end. FDT's own init does not look at it —
        // which is the point: this is a tree the reader accepts and the audit
        // does not.
        be32(&b, 32, 0xffff)
        XCTAssertEqual(withFDT(b) { $0.validate() }, .sizes)
    }

    // The struct block starts at 56: BEGIN_NODE, the root's empty name padded
    // to four, then its first property token at 64, length at 68, nameoff at 72.
    private static let firstProperty = 64

    func testAPropertyThatRunsOffTheEnd() {
        var b = makeDTB()
        be32(&b, Self.firstProperty + 4, 0xffff)
        XCTAssertEqual(withFDT(b) { $0.validate() }, .propertyOverruns)
    }

    func testAPropertyNamePointingOutsideTheStrings() {
        var b = makeDTB()
        be32(&b, Self.firstProperty + 8, 0xffff)
        XCTAssertEqual(withFDT(b) { $0.validate() }, .badStringOffset)
    }

    func testAnUnbalancedTree() {
        var b = makeDTB()
        // turn the last END_NODE into a NOP: a node opens and never closes
        var i = 56, lastEndNode = 0
        while i + 4 <= b.count {
            let tok = (UInt32(b[i]) << 24) | (UInt32(b[i+1]) << 16) | (UInt32(b[i+2]) << 8) | UInt32(b[i+3])
            if tok == 2 { lastEndNode = i }
            if tok == 9 { break }
            i += 4
        }
        be32(&b, lastEndNode, 4)                   // FDT_NOP
        XCTAssertEqual(withFDT(b) { $0.validate() }, .unbalancedTokens)
    }

    func testARealTreePasses() throws {
        guard let path = ProcessInfo.processInfo.environment["REAL_DTB"] else {
            throw XCTSkip("set REAL_DTB to a .dtb to run this")
        }
        let bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))
        XCTAssertNil(withFDT(bytes) { $0.validate() })
    }
}

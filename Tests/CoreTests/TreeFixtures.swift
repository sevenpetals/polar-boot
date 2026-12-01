// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// A tree with nothing in it but a root, and the two-line ceremony for
/// editing one. The older test files each assemble their own; anything new
/// can start here instead.
enum TreeFixtures {
    /// `/ { }` — a valid v17 tree, header, one empty reservation slot, and an
    /// empty strings block.
    static func emptyTree() -> [UInt8] {
        var s: [UInt8] = []
        func be32(_ v: UInt32) {
            s += [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
        }
        be32(FDT.tokenBeginNode); s += [0, 0, 0, 0]   // root, empty name, padded
        be32(FDT.tokenEndNode)
        be32(FDT.tokenEnd)
        let structBlock = s
        s = []
        let reservations = [UInt8](repeating: 0, count: 16)
        let structOffset = 40 + reservations.count
        be32(0xd00d_feed)                             // magic
        be32(UInt32(structOffset + structBlock.count))// totalsize
        be32(UInt32(structOffset))                    // off_dt_struct
        be32(UInt32(structOffset + structBlock.count))// off_dt_strings
        be32(40)                                      // off_mem_rsvmap
        be32(17); be32(16); be32(0)                   // version, last_comp, boot_cpuid
        be32(0)                                       // size_dt_strings
        be32(UInt32(structBlock.count))               // size_dt_struct
        return s + reservations + structBlock
    }

    /// Open `source`, run `body`, check the tree survived, hand back the
    /// packed result.
    static func edit(_ source: [UInt8], extra: Int = 16384,
                     _ body: (inout FDTBuilder) -> Void) -> [UInt8] {
        let capacity = source.count + extra
        var out = [UInt8](repeating: 0, count: capacity)
        var written = 0
        source.withUnsafeBufferPointer { bytes in
            let fdt = FDT(at: UInt64(UInt(bitPattern: bytes.baseAddress!)))!
            out.withUnsafeMutableBytes { raw in
                var builder = FDTBuilder.open(fdt, into: raw.baseAddress!, capacity: capacity)!
                body(&builder)
                XCTAssertNil(builder.view.validate(), "the tree did not survive the edit")
                written = builder.finish()
            }
        }
        return Array(out[0..<written])
    }

    static func withTree<T>(_ bytes: [UInt8], _ body: (FDT) -> T) -> T {
        bytes.withUnsafeBufferPointer { buffer in
            body(FDT(at: UInt64(UInt(bitPattern: buffer.baseAddress!)))!)
        }
    }
}

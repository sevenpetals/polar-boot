// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// What RAM the payload may use.
//
// Not "all of DRAM with the ends reserved": the kernel would still map it and
// then not use it, which breaks `ioremap` on anything that lives up there —
// `simplefb` first of all. So `/memory` gets the usable span iBoot gave us,
// and then every `/reserved-memory` region that lies *outside* that span and
// is not `no-map` is added back as its own region, because those are memory
// the kernel does have to map: the GPU's handoff pages, a log buffer, a
// calibration blob.
//
// m1n1's `dt_set_memory` (kboot.c:350), including the three ways it refuses:
// a region that straddles either end of usable RAM, one that is not page
// aligned, and more than thirty-two of them. All three mean somebody's idea
// of the memory map is wrong, and handing that to a kernel is worse than not
// booting.
//
// This runs last for m1n1's reason: the fixups before it may allocate from
// the top of memory, and the span has to be the one that is true afterwards.

enum FDTMemory {
    /// m1n1's `MAX_MEM_REGIONS`. A tree with more than this is not a tree.
    static let maxRegions = 32

    enum Outcome {
        case ok
        /// A reserved region crosses the edge of usable RAM, or is not page
        /// aligned, or there are too many. Not recoverable: m1n1 bails too.
        case badMap
        case noSpace
    }

    static func setUsableRAM(_ builder: inout FDTBuilder, base: UInt64, size: UInt64,
                             pageSize: UInt64) -> Outcome {
        let cells = builder.view.cells(of: builder.view.root)
        guard let memory = builder.node(atPath: "/memory") else { return .badMap }
        defer { builder.release(memory) }
        guard builder.setRegPair(memory, FDT.buf("reg"), address: base, size: size, cells: cells)
        else { return .noSpace }

        let lowest = base, highest = base &+ size
        var regions = 1
        var index = 0
        while true {
            // Re-find the child by index every time round: appending to
            // `/memory` splices the tree and moves every offset in it,
            // including the one we would have been holding. There are a dozen
            // children, so the walk costs nothing and cannot go stale.
            let view = builder.view
            guard let parent = view.node(atPath: "/reserved-memory"),
                  let child = nthChild(view, of: parent, index) else { return .ok }
            index += 1

            if let status = view.property(child, "status"), FDT.equals(status.string, "disabled") {
                continue
            }
            if view.property(child, "no-map") != nil { continue }
            guard let reg = view.property(child, "reg") else { continue }
            let c = view.cells(of: parent)
            guard let start = reg.cells(c.address, at: 0),
                  let length = reg.cells(c.size, at: c.address) else { continue }
            let end = start &+ length

            if start < lowest {
                guard end <= lowest else { return .badMap }   // straddles the bottom
            } else if end > highest {
                guard start >= highest else { return .badMap } // straddles the top
            } else {
                continue                                      // already inside the span
            }
            guard (start | length) & (pageSize - 1) == 0 else { return .badMap }
            guard regions < maxRegions else { return .badMap }

            guard builder.appendRegPair(memory, FDT.buf("reg"), address: start, size: length,
                                        cells: cells) else { return .noSpace }
            regions += 1
        }
    }

    private static func nthChild(_ fdt: FDT, of parent: FDT.Node, _ index: Int) -> FDT.Node? {
        var k = 0
        var found: FDT.Node? = nil
        fdt.forEachChild(parent) { child in
            if k == index { found = child; return false }
            k += 1
            return true
        }
        return found
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Hand a payload the panel iBoot left scanning out: a `simple-framebuffer`
// node under /chosen, which is all Linux needs to keep drawing after we jump
// to it.
//
// Whether the scanout memory also needs a `/memreserve/` depends on where it
// is. On a machine where the panel lives inside the RAM we hand over, it does,
// or the kernel gives that memory to something else and the picture dissolves.
// On Apple hardware it does not: iBoot's framebuffer is above the top of usable
// RAM, so it is already outside everything we describe, and m1n1 says as much
// where it declines to reserve it ("We do not need to reserve the framebuffer,
// as it will be excluded from the usable RAM range already"). Reserving it
// anyway is not harmless — every reservation goes into a payload's allocator
// before it relocates itself, and this one points outside the memory that
// allocator knows about.
//
// Pure logic over `FDTEditor`; the caller supplies `set`, which writes one
// property (and an optional reservation) and swaps in the rebuilt tree.
// Shared with the host unit tests.

enum FDTFramebuffer {
    static let path: StaticString = "/chosen/framebuffer"

    /// A panel as the tree describes it — the payload's half of the handoff.
    struct Panel {
        let base: UInt64
        let width: Int
        let height: Int
        let strideBytes: Int
        /// In the shape `boot_args` uses, so one framebuffer works either way.
        let depth: UInt64
    }

    /// Read back what `describe` wrote, or what any other loader left. nil
    /// when the node is missing, is not a simple-framebuffer, or does not
    /// describe something we can draw on.
    static func read(_ fdt: FDT) -> Panel? {
        guard let node = fdt.node(atPath: path),
              let compatible = fdt.property(node, "compatible"),
              compatible.containsString("simple-framebuffer"),
              let cells = regCells(fdt),
              let reg = fdt.property(node, "reg"),
              let base = reg.cells(cells.address, at: 0),
              let size = reg.cells(cells.size, at: cells.address),
              let width = fdt.property(node, "width")?.u32,
              let height = fdt.property(node, "height")?.u32,
              let stride = fdt.property(node, "stride")?.u32
        else { return nil }
        var depth: UInt64 = 32
        if let format = fdt.property(node, "format") {
            if FDT.equals(format.string, "x2r10g10b10") { depth = 30 }
            else if FDT.equals(format.string, "x8r8g8b8") { depth = 32 }
            else { return nil }                  // a packing we cannot write
        }
        guard base != 0, width > 0, height > 0,
              UInt64(stride) >= UInt64(width) * 4,
              size >= UInt64(stride) * UInt64(height)
        else { return nil }
        return Panel(base: base, width: Int(width), height: Int(height),
                     strideBytes: Int(stride), depth: depth)
    }

    /// Cells for our `reg`: /chosen's if it sets them, else the root's — the
    /// walk `of_address_to_resource` does. nil if they are not usable.
    static func regCells(_ fdt: FDT) -> (address: Int, size: Int)? {
        let chosen = fdt.node(atPath: "/chosen") ?? fdt.root
        let a = Int(fdt.property(chosen, "#address-cells")?.u32
                    ?? fdt.property(fdt.root, "#address-cells")?.u32 ?? 2)
        let s = Int(fdt.property(chosen, "#size-cells")?.u32
                    ?? fdt.property(fdt.root, "#size-cells")?.u32 ?? 1)
        guard a >= 1, a <= 2, s >= 1, s <= 2 else { return nil }
        return (a, s)
    }

    /// Write the node, and reserve the scanout memory only if it is inside the
    /// RAM we are handing over — see the note above.
    static func describe(_ builder: inout FDTBuilder, base: UInt64, width: Int, height: Int,
                         strideBytes: Int, depth: UInt64,
                         insideUsableRAM: Bool = true) -> Bool {
        guard let cells = regCells(builder.view) else { return false }
        let size = UInt64(strideBytes * height)
        // Apple's tree already says `apple,simple-framebuffer, simple-framebuffer`
        // on the node it leaves for a loader to fill in. Overwriting that with
        // our own one-entry list would drop the quirk a driver may be looking
        // for, so leave a usable compatible alone.
        let keepCompatible = builder.view.node(atPath: path)
            .flatMap { builder.view.property($0, "compatible") }?
            .containsString("simple-framebuffer") ?? false

        guard let node = path.withUTF8Buffer({ builder.node(.path($0)) }) else { return false }
        defer { builder.release(node) }

        if !keepCompatible {
            guard builder.setString(node, FDT.buf("compatible"), FDT.buf("simple-framebuffer")) else {
                return false
            }
        }
        guard builder.setRegPair(node, FDT.buf("reg"), address: base, size: size, cells: cells),
              builder.setU32(node, FDT.buf("width"), UInt32(width)),
              builder.setU32(node, FDT.buf("height"), UInt32(height)),
              builder.setU32(node, FDT.buf("stride"), UInt32(strideBytes))
        else { return false }
        let format: StaticString = FramebufferFormat.bitsPerPixel(depth) == 32 ? "x8r8g8b8" : "x2r10g10b10"
        guard builder.setString(node, FDT.buf("format"), FDT.buf(format)) else { return false }
        // Apple ships this node disabled, with a zero reg, for a loader to
        // fill in — ours included. Leaving the status alone would mean
        // writing a perfectly good panel that nobody looks at.
        guard builder.setString(node, FDT.buf("status"), FDT.buf("okay")) else { return false }
        // Apple leaves the node named for the address it does not yet have.
        // m1n1 renames it to where the panel actually is, and a device tree
        // with a unit address that disagrees with its reg is a tree someone
        // will eventually believe.
        var name = NameBuffer("framebuffer@")
        name.appendHex(base)
        guard name.withBuffer({ builder.renameNode(node, to: $0) }) else { return false }
        guard insideUsableRAM else { return true }
        return builder.addReservation(base, size)
    }
}

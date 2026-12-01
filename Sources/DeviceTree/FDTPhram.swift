// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Memory a payload should be able to read after the fact.
//
// `phram` is Linux's "pretend this range of RAM is a flash chip" driver: the
// region shows up as an MTD device, so userspace can read it out of
// `/dev/mtd*`. m1n1 uses it for two things, and the cheap one is worth having on
// its own — Apple's own device tree, which iBoot left in memory and which the
// Asahi tools want to read back. Nothing has to be allocated or copied for it:
// the ADT is already there, and this only writes down where.
//
// m1n1's `dt_setup_mtd_phram` (kboot.c). It also exposes its own console log
// the same way, from a buffer it carves off the top of RAM; that half needs a
// log buffer we do not have yet.
//
// Both regions carry `no-map`, which m1n1 does not set. This is a deliberate
// divergence for the FreeBSD payload: our tree reaches it through U-Boot, which
// turns a `/reserved-memory` node into an EFI reservation only when it is
// `no-map`, and reclaims the rest as ordinary RAM. On the M1 Air (J313) the
// kernel then allocated over the live ADT and over our own log, losing both
// `no-map` keeps FreeBSD off them; FreeBSD has no `phram`
// driver, so it reads these regions directly rather than through `/dev/mtd`,
// and the lost mapping is the Linux cost of a protection FreeBSD needs. The
// one node inside usable RAM (the ADT) stays in `/memory` regardless, so this
// does not move it; the log buffer sits above the span and so drops out of
// `/memory` — which the conformance test allows against m1n1's tree.

enum FDTPhram {
    /// The page size these regions are rounded to, because `phram` maps whole
    /// pages and the kernel will refuse a partial one.
    static let page: UInt64 = 16 * 1024

    /// `/reserved-memory/flash@<phys>` for Apple's tree, labelled `adt`.
    ///
    /// It carries `no-map` (see the file header): FreeBSD would otherwise
    /// reclaim it through U-Boot and allocate over the live ADT. It sits inside
    /// usable RAM, so `FDTMemory` leaves the `/memory` span untouched either
    /// way — the `no-map` is the signal U-Boot needs to carve it out of the EFI
    /// map, not a change to what the kernel maps.
    static func setADT(_ builder: inout FDTBuilder, region: (base: UInt64, size: UInt64)) -> Bool {
        guard region.base != 0, region.size != 0 else { return true }
        let size = (region.size + page - 1) & ~(page - 1)
        return describe(&builder, address: region.base, size: size, label: "adt")
    }

    /// One phram region: the node m1n1 names after the address, so two loaders
    /// looking at the same memory agree on the node.
    static func describe(_ builder: inout FDTBuilder, address: UInt64, size: UInt64,
                         label: StaticString) -> Bool {
        guard let parent = builder.node(atPath: "/reserved-memory") else { return true }
        defer { builder.release(parent) }
        var name = NameBuffer("flash@")
        name.appendHex(address)
        guard let node = name.withBuffer({ builder.subnodeOrAdd(parent, named: $0) }) else {
            return false
        }
        defer { builder.release(node) }
        let cells = builder.view.cells(of: builder.view.root)
        return builder.setRegPair(node, FDT.buf("reg"), address: address, size: size, cells: cells)
            && builder.setString(node, FDT.buf("compatible"), "phram")
            && builder.setString(node, FDT.buf("label"), label)
            && builder.setEmpty(node, FDT.buf("no-map"))
            && builder.phandleOrAssign(node) != nil
    }
}

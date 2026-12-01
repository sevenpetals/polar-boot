// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The memory a coprocessor's firmware already lives in.
//
// iBoot loads each coprocessor's firmware into RAM before we ever run and
// leaves a table behind saying where it put it and, for the coprocessor's own
// IOMMU, what address it sees it at. Nothing may move or reuse that memory, so
// each segment becomes a `/reserved-memory` node with `no-map`, carrying an
// `iommu-addresses` triple — which device, which IOVA, how big — and the
// device gets the region's phandle appended to its `memory-region`. That is
// three edits per segment, two of them on nodes that did not exist a moment
// ago, which is why the builder hands back references that outlive a splice.
//
// m1n1's `dt_reserve_asc_firmware` and `dt_set_sep` (kboot.c), including the
// two manifests — which are not in the ADT at all. It names them by address,
// and the bytes are in iBoot's own region above the top of usable RAM, so
// reading them means mapping memory nothing describes: the one thing here that
// goes through `MachineEnvironment.bytes(at:count:)`.

enum FDTCoprocessor {
    /// Apple's `segment-ranges` entry: three addresses and a size, 32 bytes.
    static let segmentStride = 32

    /// One coprocessor's firmware segments, from `adtPath` (or `alternate`,
    /// because the same device is `isp` on one machine and `isp0` on the next)
    /// onto the device the tree calls `device`.
    ///
    /// `remap` picks which of the two IOVAs the ADT offers — the coprocessors
    /// that boot through a remapped window use the second — and `iovaBase` is
    /// OR'd in for the chips whose ISP sits high in its own address space.
    static func reserveFirmware(_ builder: inout FDTBuilder, adt: ADT,
                               adtPath: StaticString, alternate: StaticString? = nil,
                               device: StaticString, remap: Bool, iovaBase: UInt64) -> Bool {
        guard let deviceNode = builder.node(atPath: device) else { return true }
        defer { builder.release(deviceNode) }

        var found = adt.node(atPath: adtPath)
        if found == nil, let alternate { found = adt.node(atPath: alternate) }
        guard let anode = found,
              let segments = adt.property(anode, "segment-ranges") else { return true }
        guard let devicePhandle = builder.phandleOrAssign(deviceNode) else { return false }

        for index in 0..<(segments.length / segmentStride) {
            let word = index * 4                            // in 64-bit words
            guard let physical = segments.u64(at: word),
                  let iova = segments.u64(at: word + (remap ? 2 : 1)),
                  let size = segments.u32(at: index * 8 + 6) else { return false }
            // A segment that is not a whole number of pages still has to be
            // reserved by whole pages, or the kernel maps part of it.
            let page: UInt64 = 16 * 1024
            let pages: UInt64 = (UInt64(size) + page - 1) & ~(page - 1)

            var name = NameBuffer("asc-firmware@")
            name.appendHex(physical)
            guard let region = name.withBuffer({
                reserve(&builder, named: $0, compatible: "apple,asc-mem", noMap: true,
                        address: physical, size: pages)
            }) else { return false }
            let ok = builder.appendU32(region, FDT.buf("iommu-addresses"), devicePhandle)
                  && builder.appendU64(region, FDT.buf("iommu-addresses"), iova | iovaBase)
                  && builder.appendU64(region, FDT.buf("iommu-addresses"), pages)
            guard ok, let phandle = builder.phandleOrAssign(region) else { return false }
            builder.release(region)
            // m1n1 appends no name for these: the device's
            // `memory-region-names` stays as short as the tree came with.
            guard builder.appendU32(deviceNode, FDT.buf("memory-region"), phandle) else { return false }
        }
        return true
    }

    /// The SEP's firmware, which the ADT names in `/chosen/memory-map` rather
    /// than in the device's own node, and the two manifests that say what the
    /// boot chain authorised. Note the firmware is reserved *without* `no-map`:
    /// the kernel is expected to map it, so `/memory` gets it back.
    static func reserveSEPFirmware<E: MachineEnvironment>(_ builder: inout FDTBuilder, adt: ADT,
                                                        environment: E) -> Bool {
        guard let device = builder.node(atPath: "sep") else { return true }
        defer { builder.release(device) }
        guard manifests(&builder, adt, device, environment) else { return false }
        guard let map = adt.node(atPath: "/chosen/memory-map"),
              let sepfw = adt.property(map, "SEPFW"),
              let address = sepfw.u64(at: 0), let size = sepfw.u64(at: 1),
              address != 0, size != 0 else { return true }

        guard let region = reserve(&builder, named: FDT.buf("sep-firmware"),
                                   compatible: "apple,asc-mem", noMap: false,
                                   address: address, size: size),
              let phandle = builder.phandleOrAssign(region) else { return false }
        builder.release(region)
        return builder.appendU32(device, FDT.buf("memory-region"), phandle)
            && builder.appendString(device, FDT.buf("memory-region-names"), "sepfw")
    }

    /// `local-policy-manifest` and `iboot-manifest`: the signed statements of
    /// what this boot was allowed to be. The ADT gives an address and a length
    /// and nothing else, and the bytes live where only a physical read reaches
    /// them — so on a host with no recording of them the properties are left
    /// out rather than invented.
    private static func manifests<E: MachineEnvironment>(_ builder: inout FDTBuilder, _ adt: ADT,
                                                        _ device: FDTBuilder.NodeRef,
                                                        _ environment: E) -> Bool {
        guard let node = adt.node(atPath: "/chosen/boot-object-manifests") else { return true }
        return manifest(&builder, adt, node, device, environment, "lpol", "local-policy-manifest")
            && manifest(&builder, adt, node, device, environment, "ibot", "iboot-manifest")
    }

    private static func manifest<E: MachineEnvironment>(_ builder: inout FDTBuilder, _ adt: ADT,
                                                       _ node: ADT.Node,
                                                       _ device: FDTBuilder.NodeRef,
                                                       _ environment: E,
                                                       _ key: StaticString,
                                                       _ property: StaticString) -> Bool {
        guard let entry = adt.property(node, key), entry.length >= 16,
              let address = entry.u64(at: 0), let length = entry.u64(at: 1),
              address != 0, length != 0, length <= maxManifest else { return true }
        guard let blob = environment.bytes(at: address, count: Int(length)) else {
            environment.note("sep: the manifests are where we cannot read them")
            return true
        }
        return builder.setProperty(device, FDT.buf(property), blob)
    }

    /// Both manifests on this machine are a few kilobytes; anything claiming
    /// megabytes is a length we have misread, and copying it would eat the tree.
    static let maxManifest: UInt64 = 64 * 1024

    /// `/reserved-memory/isp-heap`: the working memory we carved for the ISP,
    /// and the address its own DART already sees it at. m1n1's
    /// `dt_set_isp_fwdata` (the half after the firmware versions).
    ///
    /// No DART walk: the IOVA is arithmetic — where the firmware's segments end
    /// — and the golden tree agrees (0xe54000 + 0x1ac000 = 0x1000000, the top of
    /// the window).
    static func reserveISPHeap(_ builder: inout FDTBuilder, adt: ADT) -> Bool {
        guard let device = builder.node(atPath: "isp") else { return true }
        defer { builder.release(device) }
        guard let region = ISPHeap.region(adt) else { return true }
        guard let phandle = builder.phandleOrAssign(device) else { return false }
        guard let node = reserve(&builder, named: FDT.buf("isp-heap"),
                                compatible: "apple,asc-mem", noMap: true,
                                address: region.physical, size: region.size) else { return false }
        defer { builder.release(node) }
        let name = FDT.buf("iommu-addresses")
        return builder.appendU32(node, name, phandle)
            && builder.appendU64(node, name, region.iova)
            && builder.appendU64(node, name, region.size)
    }

    /// Where the ISP's IOVAs live, which is a per-chip constant and nothing
    /// more: on the M2 Pro generation and the A16 the window is high, and
    /// everywhere else it is at zero. `isp_iova_base()` in m1n1's isp.c.
    static func ispIOVABase(_ adt: ADT) -> UInt64 {
        guard let chosen = adt.node(atPath: "/chosen"),
              let chip = adt.property(chosen, "chip-id")?.u32 else { return 0 }
        if chip >= 0x6020 && chip <= 0x6fff { return 0x100_0000_0000 }
        if chip == 0x8122 { return 0x100_0000_0000 }
        return 0
    }

    /// m1n1's `dt_get_or_add_reserved_mem`: the node if `/reserved-memory`
    /// already has one by that name, a new one with a phandle if not.
    private static func reserve(_ builder: inout FDTBuilder, named name: UnsafeBufferPointer<UInt8>,
                                compatible: StaticString, noMap: Bool,
                                address: UInt64, size: UInt64) -> FDTBuilder.NodeRef? {
        guard let parent = builder.node(atPath: "/reserved-memory") else { return nil }
        defer { builder.release(parent) }
        guard let node = builder.subnodeOrAdd(parent, named: name) else { return nil }
        let cells = builder.view.cells(of: builder.view.root)
        var ok = builder.setRegPair(node, FDT.buf("reg"), address: address, size: size, cells: cells)
                 && builder.setString(node, FDT.buf("compatible"), compatible)
        if noMap { ok = ok && builder.setEmpty(node, FDT.buf("no-map")) }
        guard ok, builder.phandleOrAssign(node) != nil else {
            builder.release(node)
            return nil
        }
        return node
    }
}

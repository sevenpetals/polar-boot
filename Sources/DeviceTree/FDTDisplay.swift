// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The memory the display is already scanning out of.
//
// The screen is on before we start and stays on through the handover, which is
// the whole reason this is delicate: the framebuffer, the display controller's
// working memory and the coprocessor's data all sit in carveouts iBoot chose,
// and the display DART is already programmed to see them at addresses nobody
// wrote down. A kernel that takes the screen over without reprogramming that
// IOMMU needs to be told both halves — where the memory is, and where the
// device thinks it is — or it repoints the scanout at a page of its own and the
// picture goes.
//
// So each region becomes a `/reserved-memory` node with `no-map` and an
// `iommu-addresses` entry per device that can see it, and the device gets the
// region in its `memory-region` list. The physical side comes out of the ADT's
// carveout map; the IOVA side exists only in the live page tables, which is
// what `MachineEnvironment.iommuAddress` is for and why this is the one fixup
// a host fixture cannot check on its own.
//
// m1n1's `dt_carveout_reserved_regions` and `dt_vram_reserved_region`, for the
// t8103 table. The dcpext regions are for the machines with more than one
// display controller and are not here.

enum FDTDisplay {
    /// (the ADT's name for the carveout, the node to make, and which of the
    /// three devices are mapped to it). m1n1's `disp_reserved_regions_t8103`,
    /// with `/vram` last because that is where m1n1 has it.
    static func forEachRegion(_ body: (StaticString, StaticString, Bool, Bool, Bool) -> Bool) {
        if !body("region-id-50", "dcp_data", true, false, false) { return }
        if !body("region-id-57", "region57", true, false, false) { return }
        // dart-dcp sid 0 and dart-disp0 sid 0 and 4 respectively
        if !body("region-id-94", "region94", true, true, false) { return }
        if !body("region-id-95", "region95", true, false, true) { return }
    }

    static func setCarveouts<E: MachineEnvironment>(_ builder: inout FDTBuilder, adt: ADT,
                                                  environment: E) -> Bool {
        // The table is per-SoC and only t8103's is ported; another machine gets
        // no display carveouts, which is what m1n1 does for a compatible it
        // does not recognise.
        guard let root = builder.view.node(atPath: "/"),
              let compatible = builder.view.property(root, "compatible"),
              compatible.containsString("apple,t8103") else { return true }
        // No dcp alias means a tree from before the display nodes existed.
        guard builder.view.node(atPath: "dcp") != nil else { return true }

        // Old trees spell it with an underscore, new ones with a hyphen.
        let piodma: StaticString = builder.view.node(atPath: "disp0_piodma") != nil
            ? "disp0_piodma" : "disp0-piodma"

        guard let map = adt.node(atPath: "/chosen/carveout-memory-map") else { return true }
        var ok = true
        forEachRegion { carveout, name, mapDCP, mapDisplay, mapPIODMA in
            guard let region = adt.property(map, carveout),
                  let address = region.u64(at: 0), let size = region.u64(at: 1),
                  address != 0, size != 0 else { ok = false; return false }
            ok = add(&builder, name: name, compatible: "apple,asc-mem",
                     address: address, size: size,
                     devices: (mapDCP ? "dcp" : nil, mapDisplay ? "disp0" : nil,
                               mapPIODMA ? piodma : nil),
                     environment: environment)
            return ok
        }
        guard ok else { return false }

        // The boot framebuffer, which the ADT keeps somewhere else entirely and
        // calls by its purpose rather than by a region number.
        if let vram = adt.node(atPath: "/vram"), let reg = adt.property(vram, "reg"),
           let address = reg.u64(at: 0), let size = reg.u64(at: 1), address != 0, size != 0 {
            guard add(&builder, name: "framebuffer", compatible: "framebuffer",
                      address: address, size: size, devices: ("dcp", "disp0", nil),
                      environment: environment) else { return false }
        }

        // The display DART comes disabled in the tree so that an older loader
        // cannot reset it and kill the scanout. We locked it instead, so the
        // kernel may have it.
        if let iommu = iommuNode(&builder, of: "disp0") {
            defer { builder.release(iommu) }
            guard builder.setString(iommu, FDT.buf("status"), "okay") else { return false }
        }
        guard let dcp = builder.node(atPath: "dcp") else { return true }
        defer { builder.release(dcp) }
        return builder.setString(dcp, FDT.buf("status"), "okay")
    }

    /// One carveout: the region node, its mappings, and the back-references.
    private static func add<E: MachineEnvironment>(_ builder: inout FDTBuilder, name: StaticString,
                                                 compatible: StaticString, address: UInt64,
                                                 size: UInt64,
                                                 devices: (StaticString?, StaticString?, StaticString?),
                                                 environment: E) -> Bool {
        var nodeName = NameBuffer(name)
        nodeName.append("@")
        nodeName.appendHex(address)
        guard let parent = builder.node(atPath: "/reserved-memory") else { return false }
        guard let region = nodeName.withBuffer({ builder.subnodeOrAdd(parent, named: $0) }) else {
            builder.release(parent)
            return false
        }
        builder.release(parent)
        let cells = builder.view.cells(of: builder.view.root)
        var ok = builder.setRegPair(region, FDT.buf("reg"), address: address, size: size, cells: cells)
              && builder.setString(region, FDT.buf("compatible"), compatible)
              && builder.setEmpty(region, FDT.buf("no-map"))
        guard ok, let regionPhandle = builder.phandleOrAssign(region) else {
            builder.release(region)
            return false
        }

        // m1n1's order, and the reason it is an order at all: every mapping
        // is written to the region first, then every back-reference to the
        // devices, so that the region's offset does not have to be found again
        // in between.
        func each(_ body: (StaticString) -> Bool) {
            if let d = devices.0, !body(d) { return }
            if let d = devices.1, !body(d) { return }
            if let d = devices.2, !body(d) { return }
        }
        each { device in
            ok = mapping(&builder, region, device: device, address: address, size: size,
                         environment: environment)
            return ok
        }
        builder.release(region)
        guard ok else { return false }
        each { device in
            guard let node = builder.node(atPath: device) else { return true }
            defer { builder.release(node) }
            ok = builder.appendU32(node, FDT.buf("memory-region"), regionPhandle)
                 && builder.appendString(node, FDT.buf("memory-region-names"), name)
            return ok
        }
        return ok
    }

    /// `(device, iova, size)` on the region, if the device's IOMMU has this
    /// memory mapped in one piece. A mapping nobody made is not an error: the
    /// region is still reserved, the device just cannot reach it.
    private static func mapping<E: MachineEnvironment>(_ builder: inout FDTBuilder,
                                                      _ region: FDTBuilder.NodeRef,
                                                      device: StaticString, address: UInt64,
                                                      size: UInt64, environment: E) -> Bool {
        guard let node = builder.node(atPath: device) else { return true }
        defer { builder.release(node) }
        guard let phandle = builder.phandleOrAssign(node) else { return false }
        guard let (iommu, stream) = iommu(builder.view, of: device),
              let iova = environment.iommuAddress(iommu: iommu, stream: stream,
                                                 paddr: address, size: size) else {
            environment.note("display: no IOMMU mapping for a carveout")
            return true
        }
        let name = FDT.buf("iommu-addresses")
        return builder.appendU32(region, name, phandle)
            && builder.appendU64(region, name, iova)
            && builder.appendU64(region, name, size)
    }

    /// A device's first `iommus` entry, as (the IOMMU's register base, stream).
    static func iommu(_ fdt: FDT, of device: StaticString) -> (UInt64, Int)? {
        guard let node = fdt.node(atPath: device),
              let iommus = fdt.property(node, "iommus"),
              let phandle = iommus.u32(at: 0), let stream = iommus.u32(at: 1),
              let iommu = fdt.node(phandle: phandle),
              let parent = fdt.parent(of: iommu),
              let (base, _) = fdt.reg(iommu, parent: parent) else { return nil }
        return (base, Int(stream))
    }

    private static func iommuNode(_ builder: inout FDTBuilder,
                                 of device: StaticString) -> FDTBuilder.NodeRef? {
        guard let node = builder.view.node(atPath: device),
              let iommus = builder.view.property(node, "iommus"),
              let phandle = iommus.u32(at: 0) else { return nil }
        return builder.node(phandle: phandle)
    }
}

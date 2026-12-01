// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The GPU's share of the tree. So far: the three regions it is handed.
//
// Apple's tree has `/arm-io/sgx` with a base and a size for each of them, and
// the tree we carry has three `/reserved-memory` nodes with a zeroed `reg`
// waiting to be filled in. They are up past the top of usable RAM — the page
// tables the firmware and the driver share, the handoff page, the TTBs — so
// filling them in is also what puts them into `/memory`, by way of
// `FDTMemory`, which runs after this and adds back everything reserved that
// falls outside the usable span.
//
// m1n1's `dt_set_region` / `dt_set_resvmem` in kboot_gpu.c. The init data the
// AGX driver is handed — three buffers whose *contents* m1n1 computes in a
// thousand lines of Rust — is not filled in yet; their sizes are, because the
// layout is generated from m1n1's own model and the sizes fall straight out of
// it. See `GPUInitDataLayout.swift`.

enum FDTGPU {
    /// Not an error when there is no `sgx` node, or the tree has no such
    /// region: it means this machine or this tree does not do GPU.
    static func setSharedRegions(_ builder: inout FDTBuilder, adt: ADT) -> Bool {
        guard let sgx = adt.node(atPath: "/arm-io/sgx") else { return true }
        return region(&builder, adt, sgx, "gfx-handoff", "/reserved-memory/uat-handoff")
            && region(&builder, adt, sgx, "gfx-shared-region", "/reserved-memory/uat-pagetables")
            && region(&builder, adt, sgx, "gpu-region", "/reserved-memory/uat-ttbs")
    }

    /// How big the three init-data buffers are.
    ///
    /// The AGX driver is handed `hw-cal-a`, `hw-cal-b` and `globals`, and it
    /// reads these three properties to know how much of each to trust. In m1n1
    /// they are `mem::size_of` of Rust structs whose layout is 86 version gates
    /// deep, and they appear nowhere as literals; here they come from
    /// `GPUInitDataLayout`, which `Tools/gpu_initdata_layout.py` generates from
    /// m1n1's own `construct` model of the same layout. If the gate set were
    /// wrong these three numbers would be wrong, so they are the checksum on it
    /// as well as the answer.
    ///
    /// The layout is per firmware version, and only 13.5's is generated, so an
    /// older or newer machine gets nothing rather than three plausible lies.
    /// The regions themselves stay disabled until the contents are ported: an
    /// enabled region full of zeros is worse than one the driver skips.
    ///
    /// m1n1's `dt_set_gpu` tail in kboot_gpu.c, which likewise gives up quietly
    /// on a tree with no `hw-cal-a` node ("Old dts").
    static func setInitDataSizes(_ builder: inout FDTBuilder, adt: ADT) -> Bool {
        guard let compatible = FDTFirmware.gpuCompatible(adt),
              FDT.equals(compatible.version, "13.5") else { return true }
        guard builder.view.node(atPath: "/reserved-memory/hw-cal-a") != nil,
              builder.view.node(atPath: "/reserved-memory/hw-cal-b") != nil,
              builder.view.node(atPath: "/reserved-memory/globals") != nil else { return true }
        guard let gpu = builder.node(atPath: "gpu") else { return true }
        defer { builder.release(gpu) }
        return builder.setU32(gpu, FDT.buf("debug,hw-cal-a-size"), UInt32(HWDataALayout.size))
            && builder.setU32(gpu, FDT.buf("debug,hw-cal-b-size"), UInt32(HWDataBLayout.size))
            && builder.setU32(gpu, FDT.buf("debug,globals-size"), UInt32(GlobalsLayout.size))
    }

    /// What each of the GPU's operating points costs: the voltage Apple
    /// calibrated for this part, and the power the driver's governor should
    /// expect at that point.
    ///
    /// The tree ships an operating-points table with plausible values in it and
    /// m1n1 overwrites them from the ADT, because the voltages are per-part —
    /// two identical-looking M1s do not run the same GPU at the same volts, and
    /// a governor working from the wrong numbers either wastes power or browns
    /// the part out.
    ///
    /// The power figure is `volt * scale * 100` with a per-SoC scale table, and
    /// that is the whole model on this chip: no floating point, nothing read
    /// from the hardware. m1n1's `dt_set_gpu` / `calc_power_t8103` in
    /// kboot_gpu.c. The leakage coefficients from the same function are *not*
    /// here: they are floats, they need the GPU powered on to count its cores,
    /// and the values the tree carries already agree with what m1n1 computes.
    static func setPerformanceStates(_ builder: inout FDTBuilder, adt: ADT) -> Bool {
        // Only t8103's power model is ported. Every other chip goes through
        // m1n1's float path, and m1n1 itself does nothing for a chip it does
        // not know.
        guard let chosen = adt.node(atPath: "/chosen"),
              adt.property(chosen, "chip-id")?.u32 == 0x8103 else { return true }
        guard let sgx = adt.node(atPath: "/arm-io/sgx"),
              let count = adt.property(sgx, "perf-state-count")?.u32,
              let tables = adt.property(sgx, "perf-state-table-count")?.u32,
              let states = adt.property(sgx, "perf-states"),
              count > 0, tables > 0 else { return true }
        // One (frequency, voltage) pair per state per cluster table.
        guard states.length == Int(count) * Int(tables) * 8,
              count == powerScaleCount else { return false }

        // Only the trees that ask for these properties get them; the upstream
        // binding does not have them.
        guard let gpu = builder.view.node(atPath: "gpu"),
              let compatible = builder.view.property(gpu, "compatible"),
              isAGX(compatible),
              let phandle = builder.view.property(gpu, "operating-points-v2")?.u32 else {
            return true
        }

        var index = 0
        while true {
            let view = builder.view
            guard let table = view.node(phandle: phandle),
                  let opp = nthChild(view, of: table, index) else { break }
            guard index < Int(count) else { return false }   // more points than states
            guard let opp = builder.nodeAt(opp) else { return false }
            defer { builder.release(opp) }

            guard let frequency = states.u32(at: index * 2),
                  let volt = states.u32(at: index * 2 + 1) else { return false }
            guard let scale = powerScale(index) else { return false }

            // In place, the way m1n1 writes them: the values exist already, so
            // nothing moves and the rest of the tree keeps its offsets.
            if builder.property(opp, "opp-microvolt") != nil {
                guard write(&builder, opp, FDT.buf("opp-microvolt"), states,
                            count: Int(count), tables: Int(tables), index: index) else { return false }
            }
            if builder.property(opp, "opp-hz") != nil {
                guard builder.setU64(opp, FDT.buf("opp-hz"), UInt64(frequency)) else { return false }
            }
            if builder.property(opp, "opp-microwatt") != nil {
                guard builder.setU32(opp, FDT.buf("opp-microwatt"), volt * scale * 100)
                else { return false }
            }
            index += 1
        }
        // Fewer operating points than the machine has states is a tree that
        // does not describe this machine.
        return index == Int(count)
    }

    /// `opp-microvolt` is one cell per cluster table, and the tables are laid
    /// out one after another in the ADT.
    private static func write(_ builder: inout FDTBuilder, _ opp: FDTBuilder.NodeRef,
                             _ name: UnsafeBufferPointer<UInt8>, _ states: ADTProperty,
                             count: Int, tables: Int, index: Int) -> Bool {
        for table in 0..<tables {
            guard let volt = states.u32(at: (index + table * count) * 2 + 1) else { return false }
            let ok = table == 0 ? builder.setU32(opp, name, volt * 1000)
                                : builder.appendU32(opp, name, volt * 1000)
            guard ok else { return false }
        }
        return true
    }

    /// m1n1's `t8103_pwr_scale`, which is a per-state multiplier and the only
    /// thing in the power model that is not out of the ADT.
    static let powerScaleCount: UInt32 = 7
    static func powerScale(_ state: Int) -> UInt32? {
        switch state {
        case 0: return 0
        case 1: return 63
        case 2: return 80
        case 3: return 108
        case 4: return 150
        case 5: return 198
        case 6: return 210
        default: return nil
        }
    }

    /// m1n1's `downstream_dtb`: the trees whose GPU node is the Asahi one
    /// rather than the upstream binding.
    private static func isAGX(_ compatible: FDTProperty) -> Bool {
        compatible.containsString("apple,agx-t8103") || compatible.containsString("apple,agx-t8112")
            || compatible.containsString("apple,agx-t6000") || compatible.containsString("apple,agx-t6001")
            || compatible.containsString("apple,agx-t6002") || compatible.containsString("apple,agx-t6020")
            || compatible.containsString("apple,agx-t6021") || compatible.containsString("apple,agx-t6022")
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

    /// One `<base, size>` pair out of the ADT and into a region that the
    /// carried tree left disabled and zeroed.
    private static func region(_ builder: inout FDTBuilder, _ adt: ADT, _ sgx: ADT.Node,
                               _ name: StaticString, _ path: StaticString) -> Bool {
        guard let base = value(adt, sgx, name, "-base"), base != 0,
              let size = value(adt, sgx, name, "-size"), size != 0,
              let node = builder.node(atPath: path) else { return true }
        defer { builder.release(node) }
        let cells = builder.view.cells(of: builder.view.root)
        return builder.setString(node, FDT.buf("status"), "okay")
            && builder.setRegPair(node, FDT.buf("reg"), address: base, size: size, cells: cells)
    }

    private static func value(_ adt: ADT, _ sgx: ADT.Node,
                              _ name: StaticString, _ suffix: StaticString) -> UInt64? {
        var property = NameBuffer(name)
        property.append(suffix)
        return property.withBuffer { adt.property(sgx, name: $0)?.u64 }
    }
}

extension FDTGPU {
    /// The three init-data regions: carved, filled, and handed to the driver.
    ///
    /// This is the only fixup that puts something *into memory* rather than
    /// describing something already there. The AGX firmware reads these buffers
    /// at the addresses this writes, so the order matters: fill first, enable
    /// second. A region we could not fill stays `disabled`, because an enabled
    /// region full of zeros tells the driver to trust them.
    ///
    /// m1n1's `dt_set_resvmem` in kboot_gpu.c writes `status` and `reg` and
    /// nothing else, and leaves these three mapped so they reach `/memory`. We
    /// add `no-map`, which m1n1 does not: the FreeBSD payload reaches this tree
    /// through U-Boot, which keeps a `/reserved-memory` region out of the EFI
    /// map only when it is `no-map` and hands the rest to the kernel as ordinary
    /// RAM. On the M1 Air (J313) the kernel then allocated over `globals` and
    /// the two `hw-cal` buffers, which sit in a usable phys segment, corrupting
    /// the data the AGX firmware had just been handed. `no-map`
    /// also drops them from `/memory`; the conformance test allows the resulting
    /// `/memory` divergence against m1n1's tree.
    static func setInitDataRegions<E: MachineEnvironment>(_ builder: inout FDTBuilder, adt: ADT,
                                                          environment: E) -> Bool {
        guard let compatible = FDTFirmware.gpuCompatible(adt),
              FDT.equals(compatible.version, "13.5"),
              let power = GPUPowerConfig.read(adt, environment: environment) else { return true }

        guard fill(environment, at: GPUInitDataRegions.hwDataA,
                   size: HWDataALayout.size, { GPUInitData.fillHWDataA($0, power: power) }),
              fill(environment, at: GPUInitDataRegions.hwDataB,
                   size: HWDataBLayout.size, { GPUInitData.fillHWDataB($0, power: power) }),
              fill(environment, at: GPUInitDataRegions.globals,
                   size: GlobalsLayout.size, { GPUInitData.fillGlobals($0, power: power) })
        else {
            environment.warn("GPU: cannot reach the init data's memory; regions left disabled")
            return true
        }

        return enable(&builder, "/reserved-memory/hw-cal-a",
                      GPUInitDataRegions.hwDataA, GPUInitDataRegions.hwDataASize)
            && enable(&builder, "/reserved-memory/hw-cal-b",
                      GPUInitDataRegions.hwDataB, GPUInitDataRegions.hwDataBSize)
            && enable(&builder, "/reserved-memory/globals",
                      GPUInitDataRegions.globals, GPUInitDataRegions.globalsSize)
    }

    /// Zero the whole carving and then write the struct into the front of it.
    /// m1n1 memsets only the struct's length, but its allocator hands out pages
    /// that were already zero; ours may not have been, and the difference would
    /// be invisible until the firmware read past the struct.
    private static func fill<E: MachineEnvironment>(_ environment: E, at address: UInt64?,
                                                   size: Int, _ body: (GPUBuffer) -> Void) -> Bool {
        guard let address else { return false }
        let carved = Int(TopOfMemory.align(UInt64(size)))
        guard let memory = environment.writableMemory(at: address, count: carved) else {
            return false
        }
        let whole = GPUBuffer(memory, size: carved)
        whole.zero()
        body(GPUBuffer(memory, size: size))
        return true
    }

    private static func enable(_ builder: inout FDTBuilder, _ path: StaticString,
                               _ address: UInt64?, _ size: UInt64) -> Bool {
        guard let address, let node = builder.node(atPath: path) else { return true }
        defer { builder.release(node) }
        let cells = builder.view.cells(of: builder.view.root)
        return builder.setString(node, FDT.buf("status"), "okay")
            && builder.setRegPair(node, FDT.buf("reg"), address: address, size: size, cells: cells)
            && builder.setEmpty(node, FDT.buf("no-map"))
    }
}

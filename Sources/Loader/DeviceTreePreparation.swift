// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The device tree a payload is handed: what gets written into it, and in
// what order.
//
// This is the only copy of that sequence. The machine runs it and so does
// the host conformance test, because the ordering *is* the product — m1n1
// writes /memory last on purpose, since the fixups before it can allocate
// from the top of RAM — and an ordering that only exists on the machine is
// an ordering that gets checked once a run.

enum DeviceTreePreparation {
    /// Whole pages, because that is how they are allocated. 16 KB on every
    /// machine this runs on; `Loader` asserts it against the allocator.
    static let pageSize = 16 * 1024

    enum Failure {
        case noSpace
        case missingNode
        case badPanel
        case badMemory
        /// A FreeBSD command line longer than the kernel reads.
        case bootargsTooLong
    }

    /// m1n1's rule, so a tree that fits there fits here: the tree plus 96 KB,
    /// plus room for the command line. The tree m1n1 hands over is 35 KB
    /// bigger than the one it carries, so this is not slack, it is the
    /// working space.
    static func capacity(forTotalSize size: Int, bootargs: Int) -> Int {
        let wanted = size + 6 * pageSize + bootargs
        return ((wanted + pageSize - 1) / pageSize) * pageSize
    }

    /// Everything, in order. Does not pack: the caller decides when it is
    /// finished with the tree.
    static func apply<E: MachineEnvironment>(_ builder: inout FDTBuilder,
                                             facts: MachineFacts,
                                             environment: E) -> Failure? {
        // First, the two things a payload must not walk over: the tree itself
        // — the whole buffer, not just the bytes in use, because the payload
        // may open it for editing in place — and our own image, which is
        // still running. m1n1 does both before its first edit.
        if let (base, size) = facts.treeBuffer, size > 0 {
            guard builder.addReservation(base, size) else { return .noSpace }
        }
        if let (base, size) = facts.image, size > 0 {
            guard builder.addReservation(base, size) else { return .noSpace }
        }
        // A display left lit keeps its DCP running on our pages; a payload
        // that reuses them corrupts the DART tables under the scanout and the
        // screen dies the moment its kernel starts allocating.
        for (base, size) in facts.liveDevices where size > 0 {
            guard builder.addReservation(base, size) else { return .noSpace }
        }
        if let (base, size) = facts.initrd {
            guard let chosen = builder.node(.path(FDT.buf("/chosen"))) else { return .missingNode }
            let ok = builder.setU64(chosen, FDT.buf("linux,initrd-start"), base)
                  && builder.setU64(chosen, FDT.buf("linux,initrd-end"), base + size)
            builder.release(chosen)
            guard ok else { return .noSpace }
        }
        if let args = facts.bootargs, args.count > 0 {
            guard let chosen = builder.node(.path(FDT.buf("/chosen"))) else { return .missingNode }
            defer { builder.release(chosen) }
            if facts.payload == .freebsd {
                switch FDTFreeBSD.setBootargs(&builder, chosen, args) {
                case .ok: break
                case .noSpace: return .noSpace
                case .tooLong: return .bootargsTooLong
                }
            } else {
                guard builder.setString(chosen, FDT.buf("bootargs"), args) else { return .noSpace }
            }
        }
        if let panel = facts.panel {
            guard FDTFramebuffer.regCells(builder.view) != nil else { return .badPanel }
            // Only worth reserving where it could be handed away: on this
            // hardware the panel is above the top of usable RAM, and a
            // reservation outside the memory we describe is something a payload
            // has to cope with for no benefit.
            var inside = true
            if let (base, size) = facts.usableRAM {
                let end = UInt64(panel.strideBytes * panel.height)
                inside = panel.base >= base && panel.base + end <= base + size
            }
            guard FDTFramebuffer.describe(&builder, base: panel.base, width: panel.width,
                                          height: panel.height, strideBytes: panel.strideBytes,
                                          depth: panel.depth,
                                          insideUsableRAM: inside) else { return .noSpace }
        }
        // What only Apple's tree knows: the firmware this machine last
        // booted, iBoot's entropy, who the machine is. m1n1's order, which is
        // the tail of `dt_set_chosen` and then `dt_set_serial_number` and
        // `dt_set_smbios`.
        if let adt = facts.adt {
            guard FDTChosen.setFirmwareVersions(&builder, adt: adt),
                  FDTChosen.setSeeds(&builder, adt: adt, mix: facts.virtualBase),
                  FDTIdentity.setSerialNumber(&builder, adt: adt),
                  FDTIdentity.setSMBIOS(&builder, adt: adt) else { return .noSpace }
        }

        // Apple's own tree, as something a payload can read: iBoot left it in
        // memory and the Asahi tools want it back. Nothing is copied — this only
        // writes down where it already is.
        if let region = facts.adtRegion {
            guard FDTPhram.setADT(&builder, region: region) else { return .noSpace }
        }
        // And our own console log, in the ring carved for it at boot, so a
        // payload can read what we said before we handed over.
        if let region = LogBuffer.region() {
            guard FDTPhram.describe(&builder, address: region.base, size: region.size,
                                    label: "polar-boot.log") else { return .noSpace }
        }

        // The per-machine things no carried tree can know: the MAC addresses
        // and the radios' calibration, and which firmware the coprocessors are
        // expecting. m1n1's order again — the radios come right after the CPUs.
        if let adt = facts.adt {
            guard FDTRadio.setMACAddresses(&builder, adt: adt),
                  FDTRadio.setWiFi(&builder, adt: adt),
                  FDTRadio.setBluetooth(&builder, adt: adt),
                  FDTFirmware.setDeviceVersions(&builder, adt: adt) else { return .noSpace }
        }

        // Every core but the one we are on is a core nobody started, and a
        // spin-table entry with a zero release address is worse than no node.
        guard FDTCPUs.pruneToBootCPU(&builder, bootCPU: facts.bootCPU) else { return .noSpace }

        // U-Boot binds no driver before it relocates unless the node says so,
        // and a console it cannot bind that early is no console at all.
        guard FDTUBoot.markConsoleEarly(&builder) else { return .noSpace }

        // The display, while it is still running: where its carveouts are and
        // where the display DART has them mapped. This has to come before
        // `/memory`, like every other reservation, and before the GPU's
        // regions only because that is m1n1's order.
        if let adt = facts.adt {
            guard FDTDisplay.setCarveouts(&builder, adt: adt, environment: environment)
            else { return .noSpace }
        }

        // The USB-C PHYs, which nothing sets up until a cable appears, so what
        // goes in is the tunables themselves for the driver to apply later.
        // m1n1 runs this right after its U-Boot pass, and the calibration it
        // copies is the first thing in the tree that comes out of a register
        // rather than out of the ADT.
        if let adt = facts.adt {
            guard FDTTunables.setATCPHY(&builder, adt: adt, environment: environment)
            else { return .noSpace }
        }

        // Then, in m1n1's order, the memory the coprocessors' firmware is
        // already sitting in, and `/chosen` once more for the keyboard. All of
        // this has to happen before `/memory`: a region outside usable RAM is
        // only on the map if `/memory` sees it there.
        if let adt = facts.adt {
            guard FDTGPU.setPerformanceStates(&builder, adt: adt),
                  FDTGPU.setSharedRegions(&builder, adt: adt),
                  FDTGPU.setInitDataSizes(&builder, adt: adt),
                  FDTGPU.setInitDataRegions(&builder, adt: adt, environment: environment),
                  FDTCoprocessor.reserveSEPFirmware(&builder, adt: adt, environment: environment),
                  FDTIdentity.setNVRAM(&builder, adt: adt),
                  FDTChosen.setKeyboardLayout(&builder, adt: adt),
                  FDTCoprocessor.reserveFirmware(&builder, adt: adt, adtPath: "/arm-io/isp",
                                                 alternate: "/arm-io/isp0", device: "isp",
                                                 remap: false,
                                                 iovaBase: FDTCoprocessor.ispIOVABase(adt)),
                  FDTCoprocessor.reserveISPHeap(&builder, adt: adt)
            else { return .noSpace }
        }

        // A FreeBSD kernel booted directly ignores `/memreserve/`, so each one
        // is said again where it does look. After every fixup that reserves,
        // and before `/memory`, like every other reservation.
        if facts.payload == .freebsd {
            guard FDTFreeBSD.mirrorReservations(&builder) else { return .noSpace }
        }

        // Last, the way m1n1 does it: what RAM the payload may use is only
        // settled once everything that might carve some off has run.
        // What is left after the carvings above, which is the whole reason
        // `/memory` is written last.
        if let (base, size) = TopOfMemory.usableRAM ?? facts.usableRAM,
           builder.view.child(builder.view.root, deviceType: "memory") != nil {
            switch FDTMemory.setUsableRAM(&builder, base: base, size: size,
                                          pageSize: UInt64(pageSize)) {
            case .ok: break
            case .noSpace: return .noSpace
            case .badMap: return .badMemory
            }
        }
        return nil
    }

    /// A one-line identity for a prepared tree. The machine prints it and the
    /// host test prints it; equal means the machine ran the sequence the host
    /// checked, and every change after that can be judged on the host.
    static func fingerprint(_ fdt: FDT) -> (crc: UInt32, nodes: Int, properties: Int) {
        var crc = CRC32()
        crc.update(UnsafeBufferPointer(start: fdt.base.assumingMemoryBound(to: UInt8.self),
                                       count: fdt.totalSize))
        var nodes = 0, properties = 0
        fdt.forEachNode { node, _ in
            nodes += 1
            fdt.forEachProperty(node) { _, _ in properties += 1; return true }
            return true
        }
        return (crc.value, nodes, properties)
    }
}

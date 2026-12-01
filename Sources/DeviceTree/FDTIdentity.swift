// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Who the machine is, for the payload's benefit rather than the kernel's.
//
// U-Boot's `sysinfo-smbios` driver reads a little tree of strings and turns it
// into the SMBIOS tables an EFI payload expects, which is how FreeBSD's
// `loader.efi` and anything else EFI-shaped learns it is running on a
// MacBookAir10,1 rather than on nothing in particular. None of it is in the
// tree we are handed — Apple's own tree is where the serial number, the model
// and the board name live.
//
// Ports of `dt_set_serial_number` and `dt_set_smbios` in m1n1's kboot.c. Where
// m1n1 bails on a missing ADT property we skip the node instead: a payload
// that boots without SMBIOS tables is better off than one that does not boot.

enum FDTIdentity {
    /// `/serial-number`, which is also what Linux prints in its banner.
    static func setSerialNumber(_ builder: inout FDTBuilder, adt: ADT) -> Bool {
        guard let serial = adt.property(adt.root, "serial-number")?.string,
              serial.count > 0 else { return true }
        let root = builder.root
        defer { builder.release(root) }
        return builder.setString(root, FDT.buf("serial-number"), serial)
    }

    /// `/smbios/smbios/{system,baseboard,chassis}`, the shape U-Boot's
    /// sysinfo driver looks for.
    static func setSMBIOS(_ builder: inout FDTBuilder, adt: ADT) -> Bool {
        guard let manufacturer = adt.property(adt.root, "manufacturer")?.string,
              let model = adt.property(adt.root, "model")?.string,
              let serial = adt.property(adt.root, "serial-number")?.string,
              let board = adt.property(adt.root, "target-type")?.string else { return true }

        let root = builder.root
        defer { builder.releaseAll() }
        guard let outer = builder.subnodeOrAdd(root, named: FDT.buf("smbios")),
              builder.setString(outer, FDT.buf("compatible"), "u-boot,sysinfo-smbios"),
              let inner = builder.subnodeOrAdd(outer, named: FDT.buf("smbios"))
        else { return false }

        guard let system = builder.subnodeOrAdd(inner, named: FDT.buf("system")),
              builder.setString(system, FDT.buf("manufacturer"), manufacturer),
              builder.setString(system, FDT.buf("product"), model),
              builder.setString(system, FDT.buf("serial"), serial)
        else { return false }
        builder.release(system)

        guard let baseboard = builder.subnodeOrAdd(inner, named: FDT.buf("baseboard")),
              builder.setString(baseboard, FDT.buf("manufacturer"), manufacturer),
              builder.setString(baseboard, FDT.buf("product"), board)
        else { return false }
        builder.release(baseboard)

        guard let chassis = builder.subnodeOrAdd(inner, named: FDT.buf("chassis")),
              builder.setString(chassis, FDT.buf("manufacturer"), manufacturer),
              builder.setU32(chassis, FDT.buf("chassis-type"), enclosure(builder.view))
        else { return false }
        return true
    }

    /// The nvram partition of the boot flash, which holds the machine's own
    /// variables — U-Boot and the kernel both want it, and the tree carries a
    /// disabled placeholder because only Apple's tree knows where it is.
    ///
    /// m1n1's `dt_set_nvram`, including its refusal: if the partition is not
    /// exactly where every machine so far has had it, leave the placeholder
    /// alone rather than point a writer at the wrong part of the flash.
    static func setNVRAM(_ builder: inout FDTBuilder, adt: ADT) -> Bool {
        guard let anvram = adt.node(atPath: "/arm-io/spi1/spinor/anvram"),
              let reg = adt.property(anvram, "reg"), reg.length == 8,
              let start = reg.u32(at: 0), let size = reg.u32(at: 1) else { return true }
        guard start == nvramStart, size <= nvramMaxSize else { return true }
        guard let node = builder.node(atPath: "nvram") else { return true }
        defer { builder.release(node) }
        // One cell each: this node hangs off `partitions`, which counts in
        // offsets into the flash, not in system addresses.
        return builder.setRegPair(node, FDT.buf("reg"), address: UInt64(start),
                                  size: UInt64(size), cells: (1, 1))
            && builder.setString(node, FDT.buf("status"), "okay")
    }

    static let nvramStart: UInt32 = 0x70_0000
    static let nvramMaxSize: UInt32 = 0x10_0000

    /// SMBIOS enclosure types, from the tree's own `chassis-type` string.
    /// 2 is "unknown", which is what m1n1 uses when the tree does not say.
    private static func enclosure(_ fdt: FDT) -> UInt32 {
        guard let kind = fdt.property(fdt.root, "chassis-type")?.string else { return 0x02 }
        if FDT.equals(kind, "desktop") { return 0x03 }
        if FDT.equals(kind, "laptop") { return 0x09 }
        if FDT.equals(kind, "all-in-one") { return 0x0d }
        if FDT.equals(kind, "server") { return 0x11 }
        return 0x02
    }
}

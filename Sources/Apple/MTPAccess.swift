// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The MTP must be allowed to reach its power/IO registers before FreeBSD
// starts its ASC. Merely preserving the DTB does not preserve this contract:
// C m1n1 applies dart-mtp's ADT DAPF rows in kboot_boot; our loader did not.
import _Volatile

enum MTPAccess {
    private static func reg32(_ address: UInt64) -> VolatileMappedRegister<UInt32> {
        .init(unsafeBitPattern: UInt(address))
    }
    private static func reg64(_ address: UInt64) -> VolatileMappedRegister<UInt64> {
        .init(unsafeBitPattern: UInt(address))
    }

    static func prepare() -> Bool {
        guard let adt = Platform.adt,
              let armIO = adt.node(atPath: "arm-io"),
              adt.property(armIO, "compatible")?.containsString("arm-io,t8142") == true,
              let node = adt.node(atPath: "arm-io/dart-mtp") else { return true }
        // Scope the hardware change to the verified t8142/t8110 combination.
        guard adt.property(node, "compatible")?.containsString("dart,t8110") == true,
              let property = adt.property(node, "dapf-instance-0"),
              let (base, size) = adt.reg(node, index: 1), size >= 0x40,
              let table = DAPFTable(property, windowSize: size) else {
            Console.writeLine("boot: invalid MTP access-filter description"); return false
        }
        let address = adt.resolve(base, through: armIO)
        guard address & 7 == 0, address <= UInt64.max - size else { return false }
        // Some DARTs append PMGR windows to reg. Never treat one as DAPF.
        if let pmgr = Platform.pmgr {
            var i = 0
            while let (p, n) = adt.reg(pmgr.regNode, index: i) {
                let p = adt.resolve(p, through: armIO)
                guard p <= UInt64.max - n else { return false }
                if address < p + n && p < address + size {
                    Console.writeLine("boot: MTP filter overlaps PMGR"); return false
                }
                i += 1
            }
        }
        // J813 has no clock-gates on dart-mtp. If a tree supplies gates,
        // require successful power-on rather than accessing a gated block.
        if let gates = adt.property(node, "clock-gates"), gates.length > 0 {
            guard let pmgr = Platform.pmgr, pmgr.setPower(adt, node, on: true) else { return false }
        }
        for i in 0..<table.count {
            let e = table.entry(i), row = address + UInt64(i) * 0x40
            reg32(row + 4).store(e.flags)
            reg64(row + 8).store(e.start)
            reg64(row + 16).store(e.end)
            reg32(row).store(e.control)
            reg32(row + 32).store(e.permissions)
        }
        for i in 0..<table.count {
            let e = table.entry(i), row = address + UInt64(i) * 0x40
            guard e.matches(start: reg64(row + 8).load(), end: reg64(row + 16).load(),
                            control: reg32(row).load(), flags: reg32(row + 4).load(),
                            permissions: reg32(row + 32).load()) else {
                Console.writeLine("boot: MTP access-filter readback failed"); return false
            }
        }
        Console.write("boot: MTP access filter "); Console.writeDecimal(UInt64(table.count))
        Console.writeLine(" rows verified")
        return true
    }
}

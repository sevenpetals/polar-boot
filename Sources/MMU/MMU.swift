// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Stage-1 MMU control for the current EL (EL2 non-VHE on QEMU and under
// m1n1). TCR/MAIR/TTBR programming, enable/disable, hardware-assisted lookups.

enum MMU {
    nonisolated(unsafe) static var kernelTable: PageTable? = nil

    /// Physical address size from ID_AA64MMFR0_EL1.PARange, capped at 48 bits
    /// (we run 48-bit VAs; LPA/52-bit is not wired up).
    static var paRangeBits: UInt64 {
        switch SysReg.idAA64MMFR0 & 0xf {
        case 0: return 32
        case 1: return 36
        case 2: return 40
        case 3: return 42
        case 4: return 44
        default: return 48
        }
    }

    private static var tcrPS: UInt64 {
        switch paRangeBits {
        case 32: return 0
        case 36: return 1
        case 40: return 2
        case 42: return 3
        case 44: return 4
        default: return 5
        }
    }

    static var supports16K: Bool { (SysReg.idAA64MMFR0 >> 20) & 0xf != 0 }   // 1 = yes, 2 = yes + 52-bit
    /// HCR_EL2.E2H: at EL2 the Apple cores only ever run with VHE on, and
    /// then TCR_EL2/SCTLR_EL2 take the EL1 layout and TTBR1_EL2 is live.
    static var isVHE: Bool { CPU.currentEL == .el2 && SysReg.hcrEL2 & (1 << 34) != 0 }
    static var isEnabled: Bool { (CPU.currentEL == .el2 ? SysReg.sctlrEL2 : SysReg.sctlrEL1) & 1 != 0 }
    static var sctlr: UInt64 { CPU.currentEL == .el2 ? SysReg.sctlrEL2 : SysReg.sctlrEL1 }
    static var tcr: UInt64 { CPU.currentEL == .el2 ? SysReg.tcrEL2 : SysReg.tcrEL1 }
    static var mair: UInt64 { CPU.currentEL == .el2 ? SysReg.mairEL2 : SysReg.mairEL1 }
    static var ttbr0: UInt64 { CPU.currentEL == .el2 ? SysReg.ttbr0EL2 : SysReg.ttbr0EL1 }

    /// TCR_EL1 (E2H irrelevant): T0SZ=16, WBWA, inner, TG0=16K, EPD1, T1SZ=16, TG1=16K, IPS.
    static var tcrEL1Value: UInt64 {
        var tcr: UInt64 = 16
        tcr |= 1 << 8 | 1 << 10 | 3 << 12 | 2 << 14
        tcr |= 1 << 23
        tcr |= 16 << 16 | 1 << 30
        tcr |= tcrPS << 32
        return tcr
    }
    static let sctlrEL1RES1: UInt64 = 0x30d0_0800
    static let sctlrEL2RES1: UInt64 = 0x30c5_0830

    /// Build the identity map for the platform and turn the MMU on.
    static func enableIdentityMap() -> Bool {
        guard supports16K, let table = PageTable.allocateRoot() else { return false }

        // Every MMIO window the platform describes, as device memory, XN.
        var mmioOK = true
        Platform.forEachDeviceWindow { base, size in
            if !table.map(base.identityVirtual, to: base, size: size, .device) { mmioOK = false }
        }
        guard mmioOK else { return false }
        // All RAM: normal WB. Then tighten the image text to RWX, the rest stays RW/XN.
        guard table.map(Platform.ramBase.identityVirtual, to: Platform.ramBase,
                        size: Platform.ramSize, .normalRW) else { return false }
        let textStart = Platform.imageStart.alignedDown(to: Granule16K.pageSize)
        let textEnd = Platform.imageEnd.alignedUp(to: Granule16K.pageSize)
        guard table.map(textStart.identityVirtual, to: textStart,
                        size: textEnd - textStart, .normalRWX) else { return false }

        kernelTable = table
        activate(table)
        return true
    }

    private static func activate(_ table: PageTable) {
        var mair: UInt64 = 0
        mair |= MemoryType.normal.mairAttr    << (8 * MemoryType.normal.rawValue)
        mair |= MemoryType.device.mairAttr    << (8 * MemoryType.device.rawValue)
        mair |= MemoryType.deviceGRE.mairAttr << (8 * MemoryType.deviceGRE.rawValue)
        mair |= MemoryType.normalNC.mairAttr  << (8 * MemoryType.normalNC.rawValue)

        if CPU.currentEL == .el2 {
            let tcr: UInt64
            let res1: UInt64
            if isVHE {
                // EL2&0 regime: EL1 register layout, TTBR1 disabled by EPD1.
                tcr = tcrEL1Value
                res1 = sctlrEL1RES1
                SysReg.ttbr1EL2 = 0
            } else {
                // TCR_EL2 (E2H = 0): T0SZ=16 (48-bit), IRGN0/ORGN0 = WBWA,
                // SH0 = inner, TG0 = 0b10 (16 KB), PS from PARange, 23/31 RES1.
                var v: UInt64 = 16
                v |= 1 << 8 | 1 << 10
                v |= 3 << 12
                v |= 2 << 14
                v |= tcrPS << 16
                v |= 1 << 23 | 1 << 31
                tcr = v
                res1 = sctlrEL2RES1
            }
            SysReg.mairEL2 = mair
            SysReg.tcrEL2 = tcr
            SysReg.ttbr0EL2 = table.root.raw
            CPU.dsb(); CPU.isb()
            CPU.TLB.invalidateAllEL2()
            CPU.Cache.invalidateAllICache()
            SysReg.sctlrEL2 = (SysReg.sctlrEL2 | res1) | 1 << 0 | 1 << 2 | 1 << 12
        } else {
            // EL1 (bare EL1 on QEMU virt without virtualization, or a guest of
            // the m1n1 hypervisor): same table, EL1 register set.
            SysReg.mairEL1 = mair
            SysReg.tcrEL1 = tcrEL1Value
            SysReg.ttbr0EL1 = table.root.raw
            SysReg.ttbr1EL1 = 0
            CPU.dsb(); CPU.isb()
            CPU.TLB.invalidateAllEL1()
            CPU.Cache.invalidateAllICache()
            SysReg.sctlrEL1 = (SysReg.sctlrEL1 | sctlrEL1RES1) | 1 << 0 | 1 << 2 | 1 << 12
        }
        CPU.isb()
    }

    static func disable() {
        if CPU.currentEL == .el2 {
            SysReg.sctlrEL2 = SysReg.sctlrEL2 & ~(UInt64(1) << 0 | 1 << 2)
        } else {
            SysReg.sctlrEL1 = SysReg.sctlrEL1 & ~(UInt64(1) << 0 | 1 << 2)
        }
        CPU.isb()
        CPU.TLB.invalidateCurrentEL()
    }

    /// Make sure [pa, pa+size) is readable through the identity map, adding
    /// it if the boot-time map did not cover it. False when we are out of
    /// pages. With the MMU off there is nothing to do.
    @discardableResult
    static func mapIfNeeded(_ pa: PhysicalAddress, size: UInt64, _ attrs: MemoryAttributes = .normalRW) -> Bool {
        guard isEnabled, let table = kernelTable else { return true }
        let start = pa.alignedDown(to: Granule16K.pageSize)
        let end = (pa + size).alignedUp(to: Granule16K.pageSize)
        var p = start
        var missing = false
        while p < end {
            if table.translate(p.identityVirtual) == nil { missing = true; break }
            p = p + Granule16K.pageSize
        }
        guard missing else { return true }
        let ok = table.map(start.identityVirtual, to: start, size: end - start, attrs)
        CPU.TLB.invalidateCurrentEL()
        return ok
    }

    static func translate(_ va: VirtualAddress) -> TranslationResult? {
        kernelTable?.translate(va)
    }

    static func dumpState() {
        let el: StaticString = CPU.currentEL == .el2 ? "EL2" : "EL1"
        Console.write("  SCTLR_"); Console.write(el); Console.write(" = "); Console.writeHex(sctlr); Console.putByte(0x0a)
        Console.write("  TCR_"); Console.write(el); Console.write("   = "); Console.writeHex(tcr);   Console.putByte(0x0a)
        Console.write("  MAIR_"); Console.write(el); Console.write("  = "); Console.writeHex(mair);  Console.putByte(0x0a)
        Console.write("  TTBR0_"); Console.write(el); Console.write(" = "); Console.writeHex(ttbr0); Console.putByte(0x0a)
        if CPU.currentEL == .el2 {
            Console.write("  HCR_EL2   = "); Console.writeHex(SysReg.hcrEL2)
            Console.writeLine(isVHE ? "  (VHE)" : "  (non-VHE)")
        }
        Console.write("  PARange   = "); Console.writeDecimal(paRangeBits); Console.writeLine(" bits")
        Console.write("  pages     = "); Console.writeDecimal(PageAllocator.freePages)
        Console.write(" free / "); Console.writeDecimal(PageAllocator.pageCount); Console.writeLine(" total (16 KB)")
    }
}

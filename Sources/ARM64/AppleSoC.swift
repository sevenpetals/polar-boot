// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The handful of physical addresses a tree-less entry needs, per SoC.
//
// Entered with nothing in x0 (iBoot's recovery `go`, a probe that wrote the
// image into RAM) there is no ADT, and the early console, `earlyMark` and
// `Platform.discoverBare` all need to know where the two UARTs are before
// anything has been read. Every number here is the ADT's `reg` resolved
// through arm-io's `ranges` from each board's device tree, so the table is
// reproducible and carries nothing from a particular machine.
//
// Which entry applies comes from MIDR (`AppleCore`), the one register that
// says which chip this is without a tree. A core the table does not know
// gets `fallback` — t8103's addresses, which A16 shares — and the banner
// says so rather than pretending.
//
// Computed values and a `switch`, no array and no stored global: `identify`
// runs from `earlyMark` before the heap exists, and Embedded Swift builds an
// array global on the heap the first time it is touched.

struct AppleSoC {
    let name: StaticString
    /// `uart0`, the s5l UART (`uart-1,samsung`).
    let uart0: UInt
    /// `dockchannel-uart`, the port a debug probe's cable reaches.
    let dockChannel: UInt
    /// Where DRAM starts, when public material says. nil means "not known":
    /// the bare path then covers the image from wherever it was loaded.
    let dramBase: UInt64?

    /// M1. The J313 on the desk, verified on it.
    static var t8103: AppleSoC {
        AppleSoC(name: "t8103", uart0: 0x2_3520_0000, dockChannel: 0x2_3d12_8000, dramBase: 0x8_0000_0000)
    }
    /// A16. Identical addresses to t8103 (its ADT, `doc/hardware.md` § t8120).
    static var t8120: AppleSoC {
        AppleSoC(name: "t8120", uart0: 0x2_3520_0000, dockChannel: 0x2_3d12_8000, dramBase: 0x8_0000_0000)
    }
    /// M5. arm-io's first window is 0x0 → 0x210000000 (not 0x200000000), so
    /// nothing from t8103 carries over: uart0 0x3a5200000, dockchannel
    /// 0x388128000. The restore tree does not say where DRAM is, and the
    /// 0x800000000 every earlier SoC used is an arm-io window here (PCIe),
    /// so it is not RAM — hence nil, not a guess.
    static var t8142: AppleSoC {
        AppleSoC(name: "t8142", uart0: 0x3_a520_0000, dockChannel: 0x3_8812_8000, dramBase: nil)
    }
    /// M6 (Mac18,5 / J873gAP). arm-io's main window is back at 0x0 →
    /// 0x200000000, but the SoC MMIO block moved down to 0x300000000: uart0
    /// 0x331200000, dockchannel 0x308128000 (decoded from the J873gAP tree,
    /// `doc/hardware.md` § t8152). DRAM base not in the tree, so nil.
    static var t8152: AppleSoC {
        AppleSoC(name: "t8152", uart0: 0x3_3120_0000, dockChannel: 0x3_0812_8000, dramBase: nil)
    }

    /// What an unknown Apple core gets: the addresses M1 and A16 share. The M6's
    /// P-core part (0x73) is in `AppleCore` now, so the M6 resolves to t8152
    /// through `identify` and no longer needs this; its E/M parts are still
    /// unknown but iBoot always hands over on the P core.
    static var fallback: AppleSoC { t8103 }

    /// The entry a `AppleCore.soc` name selects.
    static func named(_ soc: StaticString) -> AppleSoC? {
        if sameString(soc, "t8103") { return t8103 }
        if sameString(soc, "t8120") { return t8120 }
        if sameString(soc, "t8142") { return t8142 }
        if sameString(soc, "t8152") { return t8152 }
        return nil
    }

    /// The SoC this core belongs to, from MIDR; nil for an Apple core the
    /// table has no addresses for, or a non-Apple core.
    static func identify(_ midr: UInt64) -> AppleSoC? {
        guard let core = AppleCore.identify(midr) else { return nil }
        return named(core.soc)
    }

    static func sameString(_ a: StaticString, _ b: StaticString) -> Bool {
        guard a.utf8CodeUnitCount == b.utf8CodeUnitCount else { return false }
        return a.withUTF8Buffer { pa in
            b.withUTF8Buffer { pb in
                for i in 0..<pa.count where pa[i] != pb[i] { return false }
                return true
            }
        }
    }
}

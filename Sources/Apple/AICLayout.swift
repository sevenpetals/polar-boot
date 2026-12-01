// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The Apple Interrupt Controller's shape, without the controller: where the
// registers of each version are and how an event word decodes. Pure
// arithmetic, so the host unit tests can check the v2 layout against the
// offsets the kext was read with; `AIC.swift` is the part that touches them.
//
// v1 (t8103) is a fixed map: INFO 0x004, EVENT 0x2004, TARGET_CPU 0x3000,
// SW_SET/CLR 0x4000/0x4080, MASK_SET/CLR 0x4100/0x4180 (m1n1's aic_regs.h).
//
// v2 (t6000, t8112, t8120, ...) is sized by the hardware: CAP0 (0x004) says
// how many interrupts and dies there are, MAXNUMIRQ (0x00c) how many the
// register banks are laid out for, and the banks follow IRQ_CFG (0x2000) —
// one word per interrupt, then five bitmaps of MAXNUMIRQ bits each: SW_SET,
// SW_CLR, MASK_SET, MASK_CLR, HW_STATE. The whole block repeats per die.
// That is m1n1's `aic23_init`; with 4096 interrupts it lands MASK_SET at
// 0x6400, MASK_CLR at 0x6600 and HW_STATE at 0x6800 with a die stride of
// 0x4a00, which is exactly what the t8120 kext hardcodes.
//
// v3 (t8122, t8142, ...) is the same shape with nothing fixed: the tree
// says where CAP0 and MAXNUMIRQ are (`cap0-offset`, `maxnumirq-offset`),
// where the banks start (`extint-baseaddress`, 0x10000 on t8142 where v2 has
// 0x2000) and how far apart the dies are (`extintrcfg-stride`,
// `intmaskset-stride`, `intmaskclear-stride`). m1n1's `aic23_init` reads
// those and otherwise treats v3 as v2, and so does this: the same
// `AIC2Layout`, with the base and the stride taken from the tree instead of
// assumed. The t8142 tree's strides are 0x4a00, which is exactly what the
// arithmetic gives for 4096 interrupts — the tree and the model agree, and
// the host test pins that.
//
// The event (acknowledge) register is **not** derivable: its offset is the
// `aic-iack-offset` property iBoot puts in the tree at run time. A restore
// image's tree does not carry it, and neither m1n1 nor the kext has a
// fallback — both give up without it.

enum AICVersion: Equatable {
    case v1, v2, v3

    var name: StaticString {
        switch self {
        case .v1: return "v1"
        case .v2: return "v2"
        case .v3: return "v3"
        }
    }
    /// v2 and v3 share the sized map and the narrow event word.
    var isSized: Bool { self != .v1 }
}

/// One word from the event register. Reading it acknowledges and masks.
struct AICEvent {
    let raw: UInt32
    let version: AICVersion

    // v1 has byte-wide fields; v2 narrows all three, and the bits above
    // them are not zero, so decoding a v2 word with v1 masks reads junk.
    var type: UInt32 { version.isSized ? (raw >> 16) & 0x7 : (raw >> 16) & 0xff }
    var number: UInt32 { version.isSized ? raw & 0x7ff : raw & 0xffff }
    var die: UInt32 { version.isSized ? (raw >> 24) & 0x7 : (raw >> 24) & 0xff }
    var isHardware: Bool { type == 1 }
    var isEmpty: Bool { raw == 0 }
}

/// The v2/v3 register map, sized from `MAXNUMIRQ`.
struct AIC2Layout: Equatable {
    /// v2's fixed offsets. On v3 the tree carries each of these.
    static let cap0: UInt = 0x004
    static let maxnumirq: UInt = 0x00c
    static let config: UInt = 0x014
    static let configEnable: UInt32 = 1
    static let irqConfig: UInt = 0x2000

    /// Interrupts each die's banks are laid out for (`MAXNUMIRQ[15:0]`).
    let maxIRQ: UInt
    /// Where IRQ_CFG starts: 0x2000 on v2, the tree's `extint-baseaddress` on v3.
    let configBase: UInt
    /// A die stride the tree insisted on, or nil to derive it from the banks.
    let strideOverride: UInt?

    init(maxIRQ: UInt, configBase: UInt = AIC2Layout.irqConfig, dieStride: UInt? = nil) {
        self.maxIRQ = maxIRQ
        self.configBase = configBase
        self.strideOverride = dieStride
    }

    /// CAP0: interrupts present [15:0], last die [27:24].
    static func interruptCount(cap0: UInt32) -> UInt32 { cap0 & 0xffff }
    static func dieCount(cap0: UInt32) -> UInt32 { ((cap0 >> 24) & 0xf) + 1 }
    /// MAXNUMIRQ: interrupts per bank [15:0], dies the banks repeat for [27:24].
    static func maxIRQ(maxnumirq: UInt32) -> UInt { UInt(maxnumirq & 0xffff) }
    static func maxDie(maxnumirq: UInt32) -> UInt { UInt((maxnumirq >> 24) & 0xf) }

    /// One bit per interrupt, in words.
    var bitmapBytes: UInt { 4 * (maxIRQ >> 5) }
    var softwareSet: UInt { configBase + 4 * maxIRQ }
    var softwareClear: UInt { softwareSet + bitmapBytes }
    var maskSet: UInt { softwareClear + bitmapBytes }
    var maskClear: UInt { maskSet + bitmapBytes }
    var hardwareState: UInt { maskClear + bitmapBytes }
    /// Distance between one die's block and the next: the five banks after
    /// IRQ_CFG, unless the tree said otherwise.
    var dieStride: UInt { strideOverride ?? (hardwareState + bitmapBytes - configBase) }

    /// Which die a global interrupt number lives on, and its number there.
    func split(_ irq: UInt32) -> (die: UInt, lane: UInt) {
        guard maxIRQ > 0 else { return (0, UInt(irq)) }         // a v1 controller carries an empty layout
        return (UInt(irq) / maxIRQ, UInt(irq) % maxIRQ)
    }
    /// The word and bit for `irq` in a bitmap bank that starts at `bank`.
    func bitmap(_ bank: UInt, _ irq: UInt32) -> (offset: UInt, bit: UInt32) {
        let (die, lane) = split(irq)
        return (bank + die * dieStride + (lane >> 5) * 4, 1 << UInt32(lane & 31))
    }
    /// The IRQ_CFG word for `irq`.
    func irqConfig(_ irq: UInt32) -> UInt {
        let (die, lane) = split(irq)
        return configBase + die * dieStride + 4 * lane
    }
}

/// The v1 map, for symmetry with the tests.
enum AIC1Layout {
    static let info: UInt = 0x004
    static let event: UInt = 0x2004
    static let targetCPU: UInt = 0x3000
    static let softwareSet: UInt = 0x4000
    static let softwareClear: UInt = 0x4080
    static let maskSet: UInt = 0x4100
    static let maskClear: UInt = 0x4180

    static func bitmap(_ bank: UInt, _ irq: UInt32) -> (offset: UInt, bit: UInt32) {
        (bank + UInt(irq >> 5) * 4, 1 << (irq & 31))
    }
}

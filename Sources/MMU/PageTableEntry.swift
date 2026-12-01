// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// AArch64 VMSAv8-64 stage-1 descriptors, 16 KB granule.

/// Memory type indices as programmed into MAIR_ELx by MMU.enable().
enum MemoryType: UInt64 {
    case normal = 0          // Normal, WB cacheable, inner shareable
    case device = 1          // Device-nGnRnE
    case deviceGRE = 2       // Device-nGnRE
    case normalNC = 3        // Normal non-cacheable

    var mairAttr: UInt64 {
        switch self {
        case .normal: return 0xff
        case .device: return 0x00
        case .deviceGRE: return 0x04
        case .normalNC: return 0x44
        }
    }
}

struct MemoryAttributes {
    var type: MemoryType
    var writable: Bool = true
    var executable: Bool = false
    /// AP[1]: also accessible from EL0. Writable EL0 pages are implicitly PXN at EL1.
    var userAccessible: Bool = false

    static let normalRWX = MemoryAttributes(type: .normal, writable: true, executable: true)
    static let normalRW  = MemoryAttributes(type: .normal, writable: true, executable: false)
    static let normalRO  = MemoryAttributes(type: .normal, writable: false, executable: false)
    static let device    = MemoryAttributes(type: .device, writable: true, executable: false)
    /// Writable, non-cacheable RAM: framebuffers and other windows an agent
    /// outside the coherency domain reads.
    static let normalNC  = MemoryAttributes(type: .normalNC, writable: true, executable: false)
}

struct PageTableEntry {
    var raw: UInt64

    static let valid: UInt64      = 1 << 0
    static let tableOrPage: UInt64 = 1 << 1       // 1: table (L0-L2) / page (L3); 0: block
    static let attrIndexShift: UInt64 = 2
    static let apEL0: UInt64      = 1 << 6        // EL0 access (ignored/RES1 in EL2 non-VHE)
    static let apReadOnly: UInt64 = 1 << 7
    static let shInner: UInt64    = 3 << 8
    static let accessFlag: UInt64 = 1 << 10
    static let xn: UInt64         = 1 << 54       // UXN/XN
    static let addressMask: UInt64 = 0x0000_ffff_ffff_c000   // bits [47:14]

    var isValid: Bool { raw & Self.valid != 0 }
    /// Meaningful only at L0-L2.
    var isTable: Bool { isValid && raw & Self.tableOrPage != 0 }
    /// Meaningful only at L3.
    var isPage: Bool { isValid && raw & Self.tableOrPage != 0 }
    var isBlock: Bool { isValid && raw & Self.tableOrPage == 0 }
    var outputAddress: PhysicalAddress { PhysicalAddress(raw & Self.addressMask) }
    var memoryType: MemoryType { MemoryType(rawValue: (raw >> Self.attrIndexShift) & 0x7) ?? .normal }
    var isWritable: Bool { raw & Self.apReadOnly == 0 }
    var isExecutable: Bool { raw & Self.xn == 0 }

    static let invalid = PageTableEntry(raw: 0)

    static func table(_ next: PhysicalAddress) -> PageTableEntry {
        PageTableEntry(raw: (next.raw & addressMask) | valid | tableOrPage)
    }

    private static func leafAttrs(_ a: MemoryAttributes) -> UInt64 {
        var v = valid | accessFlag | (a.type.rawValue << attrIndexShift)
        if a.userAccessible { v |= apEL0 }
        switch a.type {
        case .normal, .normalNC: v |= shInner
        case .device, .deviceGRE: break
        }
        if !a.writable { v |= apReadOnly }
        if !a.executable { v |= xn }
        return v
    }

    // Stage-2 leaf attributes: MemAttr[5:2], S2AP[7:6], SH[9:8], AF, XN[54].
    private static func stage2LeafAttrs(_ a: MemoryAttributes) -> UInt64 {
        var v = valid | accessFlag
        switch a.type {
        case .normal:    v |= 0b1111 << 2 | shInner
        case .normalNC:  v |= 0b0101 << 2 | shInner
        case .device:    v |= 0b0000 << 2
        case .deviceGRE: v |= 0b0001 << 2
        }
        v |= (a.writable ? 0b11 : 0b01) << 6
        if !a.executable { v |= xn }
        return v
    }

    static func stage2Block(_ pa: PhysicalAddress, _ a: MemoryAttributes) -> PageTableEntry {
        PageTableEntry(raw: (pa.raw & addressMask) | stage2LeafAttrs(a))
    }
    static func stage2Page(_ pa: PhysicalAddress, _ a: MemoryAttributes) -> PageTableEntry {
        PageTableEntry(raw: (pa.raw & addressMask) | stage2LeafAttrs(a) | tableOrPage)
    }
    /// Stage-2 S2AP[7:6]: 0b01 RO, 0b10 WO, 0b11 RW.
    var isStage2Writable: Bool { (raw >> 6) & 0b10 != 0 }
    var stage2MemoryType: MemoryType {
        switch (raw >> 2) & 0xf {
        case 0b0000: return .device
        case 0b0001: return .deviceGRE
        case 0b0101: return .normalNC
        default: return .normal
        }
    }

    static func block(_ pa: PhysicalAddress, _ a: MemoryAttributes) -> PageTableEntry {
        PageTableEntry(raw: (pa.raw & addressMask) | leafAttrs(a))
    }

    static func page(_ pa: PhysicalAddress, _ a: MemoryAttributes) -> PageTableEntry {
        PageTableEntry(raw: (pa.raw & addressMask) | leafAttrs(a) | tableOrPage)
    }
}

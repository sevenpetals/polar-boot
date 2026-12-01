// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Strongly typed addresses. The point of these wrappers is that the
// compiler refuses to pass a VA where a PA is expected (and vice versa).

protocol Address: Equatable, Comparable {
    var raw: UInt64 { get }
    init(_ raw: UInt64)
}

extension Address {
    static func < (a: Self, b: Self) -> Bool { a.raw < b.raw }
    static func + (a: Self, off: UInt64) -> Self { Self(a.raw &+ off) }
    static func - (a: Self, off: UInt64) -> Self { Self(a.raw &- off) }
    static func - (a: Self, b: Self) -> UInt64 { a.raw &- b.raw }

    func isAligned(to align: UInt64) -> Bool { raw & (align &- 1) == 0 }
    func alignedDown(to align: UInt64) -> Self { Self(raw & ~(align &- 1)) }
    func alignedUp(to align: UInt64) -> Self { Self((raw &+ align &- 1) & ~(align &- 1)) }
}

struct PhysicalAddress: Address {
    let raw: UInt64
    init(_ raw: UInt64) { self.raw = raw }
}

struct VirtualAddress: Address {
    let raw: UInt64
    init(_ raw: UInt64) { self.raw = raw }
    init(_ p: UnsafeRawPointer) { self.raw = UInt64(UInt(bitPattern: p)) }
    var pointer: UnsafeMutableRawPointer? { UnsafeMutableRawPointer(bitPattern: UInt(raw)) }
}

/// Device-side address as seen through a DART/IOMMU.
struct IOVA: Address {
    let raw: UInt64
    init(_ raw: UInt64) { self.raw = raw }
}

/// Identity-mapped world (Phase 2): the conversions are trivial but explicit,
/// so every crossing is visible in the source.
extension PhysicalAddress {
    var identityVirtual: VirtualAddress { VirtualAddress(raw) }
}
extension VirtualAddress {
    var identityPhysical: PhysicalAddress { PhysicalAddress(raw) }
}

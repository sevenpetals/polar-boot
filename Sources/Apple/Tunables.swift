// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Applying Apple's tunables: the half that needs registers.
//
// The decode is in `TunableEntries.swift`, which is also where the comment
// about the two encodings lives. This file is what a coprocessor needs before
// it will start, and it exists separately so the decode can be tested on a
// host where `VolatileMappedRegister` means nothing.

import _Volatile

extension Tunables {
    @discardableResult
    static func apply(_ property: ADTProperty, base: UInt64, verbose: Bool = false) -> Int {
        var applied = 0
        forEachWide(property) { entry in
            let address = UInt(base &+ entry.offset)
            switch entry.sizeBytes {
            case 1:
                let r = VolatileMappedRegister<UInt8>(unsafeBitPattern: address)
                r.store((r.load() & ~UInt8(truncatingIfNeeded: entry.mask))
                        | UInt8(truncatingIfNeeded: entry.value))
            case 2:
                let r = VolatileMappedRegister<UInt16>(unsafeBitPattern: address)
                r.store((r.load() & ~UInt16(truncatingIfNeeded: entry.mask))
                        | UInt16(truncatingIfNeeded: entry.value))
            case 4:
                let r = VolatileMappedRegister<UInt32>(unsafeBitPattern: address)
                r.store((r.load() & ~UInt32(truncatingIfNeeded: entry.mask))
                        | UInt32(truncatingIfNeeded: entry.value))
            case 8:
                let r = VolatileMappedRegister<UInt64>(unsafeBitPattern: address)
                r.store((r.load() & ~entry.mask) | entry.value)
            default:
                return true                      // a width we do not know: skip it
            }
            applied += 1
            if verbose {
                Console.write("  tunable +"); Console.writeHex(entry.offset, digits: 4)
                Console.write(" size "); Console.writeDecimal(UInt64(entry.sizeBytes))
                Console.write(" mask "); Console.writeHex(entry.mask, digits: 8)
                Console.write(" value "); Console.writeHex(entry.value, digits: 8)
                Console.putByte(0x0a)
            }
            return true
        }
        return applied
    }

    /// The ATC PHY's 12-byte form (`tunable_USB2PHY_HOST` and friends), which
    /// only ever names 32-bit registers.
    @discardableResult
    static func applyATC(_ property: ADTProperty, base: UInt64, verbose: Bool = false) -> Int {
        var applied = 0
        forEachATC(property) { entry in
            guard entry.sizeBytes == 4 else { return true }
            let r = VolatileMappedRegister<UInt32>(unsafeBitPattern: UInt(base &+ entry.offset))
            let before = r.load()
            let after = (before & ~UInt32(truncatingIfNeeded: entry.mask))
                        | UInt32(truncatingIfNeeded: entry.value)
            r.store(after)
            applied += 1
            if verbose { report(entry, before, r.load()) }
            return true
        }
        return applied
    }

    /// The `{u64 offset, u64 mask, u64 value}` form, 32-bit registers only.
    @discardableResult
    static func applyTriple64(_ property: ADTProperty, base: UInt64, verbose: Bool = false) -> Int {
        var applied = 0
        forEachTriple64(property) { entry in
            let r = VolatileMappedRegister<UInt32>(unsafeBitPattern: UInt(base &+ entry.offset))
            let before = r.load()
            r.store((before & ~UInt32(truncatingIfNeeded: entry.mask))
                    | UInt32(truncatingIfNeeded: entry.value))
            applied += 1
            if verbose { report(entry, before, r.load()) }
            return true
        }
        return applied
    }

    /// Apply a property in whichever of the three encodings `USBTunables` says
    /// it uses. Returns how many entries were written, or nil when the name is
    /// not in the tree.
    @discardableResult
    static func apply(_ adt: ADT, _ node: ADT.Node, _ entry: USBTunables.Entry,
                      base: UInt64, verbose: Bool = false) -> Int? {
        guard let property = adt.property(node, entry.name) else { return nil }
        switch entry.encoding {
        case .atc12: return applyATC(property, base: base, verbose: verbose)
        case .wide24: return apply(property, base: base, verbose: verbose)
        case .triple64: return applyTriple64(property, base: base, verbose: verbose)
        }
    }

    private static func report(_ entry: Entry, _ before: UInt32, _ after: UInt32) {
        Console.write("    +"); Console.writeHex(entry.offset, digits: 4)
        Console.write(" mask "); Console.writeHex(entry.mask, digits: 8)
        Console.write(" value "); Console.writeHex(entry.value, digits: 8)
        Console.write("  "); Console.writeHex(UInt64(before), digits: 8)
        Console.write(" -> "); Console.writeHex(UInt64(after), digits: 8)
        Console.putByte(0x0a)
    }

    /// A 32-bit read of somewhere that is not a normal register: the fuse
    /// block answers only 32-bit reads and raises an SError for anything else.
    static func read32(_ address: UInt64) -> UInt32 {
        VolatileMappedRegister<UInt32>(unsafeBitPattern: UInt(address)).load()
    }
}

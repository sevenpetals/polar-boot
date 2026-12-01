// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// A software float, non-IEEE754 on purpose, because m1n1's is.
//
// The AGX firmware is handed a few dozen power-governor coefficients as 32-bit
// floats. They are not constants: they come out of this part's own binning and
// fused voltages by way of add/sub/mul/div, so they have to be *computed* on the
// machine that will run them, and the result has to be the same bits macOS would
// have written.
//
// Hardware floating point is not available to do it. `Hypervisor` sets
// `CPACR_EL1 = 0`, so an FP instruction traps; more to the point, m1n1 does not
// use the FPU here either, and this port has to agree with m1n1 bit for bit, not
// with IEEE754. Those are different targets: m1n1's `mul` truncates
// (`(a >> 8) * (b >> 8) >> 16`), its `div` truncates, and `pack` biases by
// +0x100 rather than rounding to nearest even. Its own test module is headed
// "TODO: Fix failing cases" and three cases are commented out.
//
// So this is a deliberate transcription of `m1n1/rust/src/float.rs`, kept close
// enough to read side by side. Where Swift and Rust differ it is noted. The
// tests pin both halves: the cases where it agrees with real float arithmetic,
// and the cases where m1n1 knows it does not — because if one of those ever
// starts agreeing, something changed, and a GPU coefficient depends on it.
//
// Constants arrive as bit patterns rather than Swift `Float` literals: a literal
// would be a conversion at runtime, which is the FP instruction this type exists
// to avoid.

/// m1n1's `F32`.
struct SoftFloat {
    /// The IEEE754 bit pattern, which is the one thing about this that *is*
    /// IEEE754: it is what gets written into the firmware's buffer.
    let bits: UInt32

    init(bits: UInt32) { self.bits = bits }

    static let zero = SoftFloat(bits: 0)
    static let infinity = SoftFloat(bits: 0x7f80_0000)
    static let negativeInfinity = SoftFloat(bits: 0xff80_0000)

    init(_ value: Int64) { self = Unpacked(value).packed }
    init(_ value: UInt64) { self = Unpacked(unsigned: value).packed }
    init(_ value: Int) { self.init(Int64(value)) }
    init(_ value: UInt32) { self.init(UInt64(value)) }

    var negated: SoftFloat { SoftFloat(bits: bits ^ (1 << 31)) }

    static func + (a: SoftFloat, b: SoftFloat) -> SoftFloat {
        a.unpacked.adding(b.unpacked).packed
    }

    static func - (a: SoftFloat, b: SoftFloat) -> SoftFloat {
        a.unpacked.adding(b.negated.unpacked).packed
    }

    static func * (a: SoftFloat, b: SoftFloat) -> SoftFloat {
        a.unpacked.multiplied(by: b.unpacked).packed
    }

    static func / (a: SoftFloat, b: SoftFloat) -> SoftFloat {
        a.unpacked.divided(by: b.unpacked).packed
    }

    static prefix func - (a: SoftFloat) -> SoftFloat { a.negated }

    fileprivate var unpacked: Unpacked {
        Unpacked(sign: bits & (1 << 31) != 0,
                 exponent: Int32((bits >> 23) & 0xff) - 127,
                 fraction: Int64((bits & 0x7f_ffff) | 0x80_0000) << 9).normalised
    }
}

/// m1n1's `F32U`: the number pulled apart, with a 64-bit fraction so the
/// intermediate products have somewhere to go.
private struct Unpacked {
    var sign: Bool
    var exponent: Int32
    var fraction: Int64

    init(sign: Bool, exponent: Int32, fraction: Int64) {
        self.sign = sign
        self.exponent = exponent
        self.fraction = fraction
    }

    init(_ value: Int64) {
        // `v.abs()` in Rust, which would trap on Int64.min; the magnitude is
        // the same number and does not.
        self.init(sign: value < 0, exponent: 32, fraction: Int64(bitPattern: value.magnitude))
        self = normalised
    }

    init(unsigned value: UInt64) {
        var value = value
        var exponent: Int32 = 32
        if value >= (1 << 63) {
            exponent = 31
            value >>= 1
        }
        self.init(sign: false, exponent: exponent, fraction: Int64(value))
        self = normalised
    }

    var isZero: Bool { fraction == 0 || exponent < -126 }
    var isInfinite: Bool { exponent > 127 }

    /// Shift the fraction down, giving up entirely past 63 — the value is so
    /// much smaller than what it is being added to that it is not there.
    mutating func shiftRight(_ shift: Int32) {
        if shift > 63 {
            exponent = 0
            fraction = 0
        } else {
            fraction >>= shift
        }
    }

    /// Bring two numbers to the same exponent so their fractions can be added.
    static func align(_ a: inout Unpacked, _ b: inout Unpacked) {
        if a.exponent > b.exponent {
            b.shiftRight(a.exponent - b.exponent)
            b.exponent = a.exponent
        } else {
            a.shiftRight(b.exponent - a.exponent)
            a.exponent = b.exponent
        }
    }

    /// Truncating, not rounding. This is one of the two places the result
    /// parts company with IEEE754.
    func multiplied(by other: Unpacked) -> Unpacked {
        Unpacked(sign: sign != other.sign,
                 exponent: exponent + other.exponent,
                 fraction: ((fraction >> 8) * (other.fraction >> 8)) >> 16)
    }

    func divided(by other: Unpacked) -> Unpacked {
        guard other.fraction != 0, !isInfinite else {
            return (sign ? SoftFloat.negativeInfinity : SoftFloat.infinity).unpacked
        }
        return Unpacked(sign: sign != other.sign,
                        exponent: exponent - other.exponent,
                        fraction: (fraction << 24) / (other.fraction >> 8))
    }

    func adding(_ other: Unpacked) -> Unpacked {
        var a = self
        var b = other
        Unpacked.align(&a, &b)
        a.fraction += a.sign == b.sign ? b.fraction : -b.fraction
        if a.fraction < 0 {
            a.sign = !a.sign
            a.fraction = -a.fraction
        }
        return a
    }

    /// Put the fraction back in the range the format wants, moving the exponent
    /// to match. Swift's shifts saturate rather than wrap, which is what this
    /// wants where Rust's would be undefined.
    var normalised: Unpacked {
        var out = self
        let leading = Int32(fraction.leadingZeroBitCount)
        if leading > 31 {
            out.fraction <<= leading - 31
            out.exponent -= leading - 31
        } else if leading < 31 {
            out.fraction >>= 31 - leading
            out.exponent += 31 - leading
        }
        if out.isZero {
            return Unpacked(sign: out.sign, exponent: 0, fraction: 0)
        }
        return out
    }

    /// Back to bits. The `+ 0x100` is the other place this is not IEEE754: a
    /// bias towards the next value up, where the standard says round to nearest
    /// and ties to even.
    var packed: SoftFloat {
        var out = normalised
        if !out.isZero {
            out.fraction += 0x100
            out = out.normalised
        }
        if out.isInfinite {
            return out.sign ? SoftFloat.negativeInfinity : SoftFloat.infinity
        }
        if out.isZero {
            return SoftFloat(bits: out.sign ? 0x8000_0000 : 0)
        }
        return SoftFloat(bits: (out.sign ? UInt32(1) << 31 : 0)
                             | UInt32(out.exponent + 127) << 23
                             | UInt32(truncatingIfNeeded: (out.fraction >> 9) & 0x7f_ffff))
    }
}

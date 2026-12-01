// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Number parsing for the monitor. Pure; shared with the host unit tests.

/// `0x`-prefixed hex or decimal; underscores are ignored. nil on any junk.
func parseNumber(_ t: UnsafeBufferPointer<UInt8>) -> UInt64? {
    var i = 0
    var radix: UInt64 = 10
    if t.count >= 2, t[0] == UInt8(ascii: "0"), t[1] == UInt8(ascii: "x") || t[1] == UInt8(ascii: "X") {
        radix = 16; i = 2
    }
    if i >= t.count { return nil }
    var v: UInt64 = 0
    var digits = 0
    while i < t.count {
        let c = t[i]
        var d: UInt64
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): d = UInt64(c - UInt8(ascii: "0"))
        case UInt8(ascii: "a")...UInt8(ascii: "f"): d = UInt64(c - UInt8(ascii: "a")) + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): d = UInt64(c - UInt8(ascii: "A")) + 10
        case UInt8(ascii: "_"): i += 1; continue
        default: return nil
        }
        if d >= radix { return nil }
        let (m, o1) = v.multipliedReportingOverflow(by: radix)
        let (r, o2) = m.addingReportingOverflow(d)
        if o1 || o2 { return nil }
        v = r
        digits += 1
        i += 1
    }
    return digits > 0 ? v : nil
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// 16 KB translation granule geometry. Pure arithmetic; shared with the
// host unit tests.

enum Granule16K {
    static let pageShift: UInt64 = 14
    static let pageSize: UInt64 = 1 << pageShift
    static let indexBits: UInt64 = 11
    static let entries = 1 << 11
    static let l3Shift: UInt64 = 14
    static let l2Shift: UInt64 = 25
    static let l1Shift: UInt64 = 36
    static let l0Shift: UInt64 = 47
    static let l2BlockSize: UInt64 = 1 << l2Shift     // 32 MB

    static func shift(level: Int) -> UInt64 {
        switch level {
        case 0: return l0Shift
        case 1: return l1Shift
        case 2: return l2Shift
        default: return l3Shift
        }
    }
    static func index(_ va: VirtualAddress, level: Int) -> Int {
        Int((va.raw >> shift(level: level)) & ((1 << indexBits) - 1))
    }
}

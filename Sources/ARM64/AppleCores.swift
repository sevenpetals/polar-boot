// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Apple's MIDR part numbers, for saying which core and which SoC this is
// before any device tree has been read — and for a tree-less entry, where it
// is the only thing that says.
//
// Numbers from xnu's osfmk/arm/cpuid.h (`CPU_PART_*`) and m1n1's src/midr.h;
// the two agree where they overlap. Only chips this tree has a reason to name
// are here.
//
// A `switch`, not a table. `identify` runs from `earlyMark`, the first thing
// `entry()` does, before the heap exists; an array global would be built on
// first use and Embedded Swift builds arrays on the heap, which is a trap in
// `posix_memalign` with nothing on the console to say so.

struct AppleCore {
    let part: UInt64
    let soc: StaticString
    let name: StaticString
    let efficiency: Bool

    static let appleImplementer: UInt64 = 0x61

    static func part(of midr: UInt64) -> UInt64 { (midr >> 4) & 0xfff }
    static func isApple(_ midr: UInt64) -> Bool { (midr >> 24) & 0xff == appleImplementer }

    /// The core a MIDR names, nil for one not in the table (or not Apple's).
    static func identify(_ midr: UInt64) -> AppleCore? {
        guard isApple(midr) else { return nil }
        let p = part(of: midr)
        switch p {
        case 0x22: return AppleCore(part: p, soc: "t8103", name: "Icestorm", efficiency: true)
        case 0x23: return AppleCore(part: p, soc: "t8103", name: "Firestorm", efficiency: false)
        case 0x24: return AppleCore(part: p, soc: "t6000", name: "Icestorm", efficiency: true)
        case 0x25: return AppleCore(part: p, soc: "t6000", name: "Firestorm", efficiency: false)
        case 0x30: return AppleCore(part: p, soc: "t8110", name: "Blizzard", efficiency: true)
        case 0x31: return AppleCore(part: p, soc: "t8110", name: "Avalanche", efficiency: false)
        case 0x32: return AppleCore(part: p, soc: "t8112", name: "Blizzard", efficiency: true)
        case 0x33: return AppleCore(part: p, soc: "t8112", name: "Avalanche", efficiency: false)
        // A16: xnu's H15 "Sawtooth"/"Everest" (0x40/0x41). m1n1 has no entry;
        // its 0x42/0x43 are t8122.
        case 0x40: return AppleCore(part: p, soc: "t8120", name: "Sawtooth", efficiency: true)
        case 0x41: return AppleCore(part: p, soc: "t8120", name: "Everest", efficiency: false)
        case 0x42: return AppleCore(part: p, soc: "t8122", name: "Sawtooth", efficiency: true)
        case 0x43: return AppleCore(part: p, soc: "t8122", name: "Everest", efficiency: false)
        // M5: xnu's H17G "Hidra" (0x62/0x63, xnu-12377.41 and later). The
        // J813AP tree still spells the cores `apple,sawtooth` / `apple,everest`,
        // so the ADT cannot tell an M5 from an A16; MIDR can.
        case 0x62: return AppleCore(part: p, soc: "t8142", name: "Hidra E", efficiency: true)
        case 0x63: return AppleCore(part: p, soc: "t8142", name: "Hidra P", efficiency: false)
        // M6 (t8152). Read off the bench M6 on 2026-09-26: the boot core reports
        // MIDR 0x611f0731, part 0x073, MPIDR aff1=1/aff0=0 = the P (everest)
        // cluster, macOS's "Super" tier. The E and M clusters' parts are not
        // known yet — they need a boot on those cores (SMP). Absent from public
        // xnu (M6 = macOS 27) and m1n1, so this is a first-hand value.
        case 0x73: return AppleCore(part: p, soc: "t8152", name: "Everest (Super)", efficiency: false)
        default: return nil
        }
    }
}

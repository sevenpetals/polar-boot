// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The ISP's heap: where the camera's coprocessor gets its working memory.
//
// iBoot loads the ISP's firmware but not its heap; that is the loader's job, and
// the kernel has to be told where it went. The arithmetic is all in Apple's tree
// plus one constant per SoC:
//
//   * the IOVA is where the firmware's own segments end — the last
//     `segment-ranges` entry's `iova + size`, which the ISP's DART already maps;
//   * the top of the ISP's address space is a per-SoC, per-firmware constant
//     (m1n1's table in isp.c). For t8103 with macOS 13.5 it is 0x1000000;
//   * the size is the difference, and the memory comes off the top of RAM.
//
// m1n1 keys that table on the ISP's *version register*, which it reads after
// powering the block on. The version is a constant per SoC (t8103 always answers
// 0xb0090), so the table here is keyed on the chip and the version read is a
// check rather than a lookup — which keeps the arithmetic testable on a host
// and leaves the one thing that needs hardware where it belongs. `ISP.version`
// is that check; note that reading the register with the block powered down is a
// data abort, not a zero.
//
// m1n1 neither fills the heap nor maps it: the ISP's DART already covers that
// IOVA range, and the firmware writes its own contents.

enum ISPHeap {
    /// Carved once per boot, however many trees we go on to prepare. m1n1 is
    /// not re-entrant here and simply allocates again; we prepare trees more
    /// than once per run (the monitor's `fdt prepare`), and a heap that moved
    /// between them would make the tree depend on how often it was asked for.
    nonisolated(unsafe) static private(set) var carved: UInt64? = nil

    /// The top of the ISP's IOVA window, by chip and OS firmware major/minor.
    /// m1n1's `isp.c:112-165`, which reaches the same answer through the
    /// version register.
    static func addressSpaceTop(chip: UInt32, firmware: UnsafeBufferPointer<UInt8>) -> UInt64? {
        switch chip {
        case 0x8103:
            if FDT.equals(firmware, "13.5") { return 0x100_0000 }
            if FDT.equals(firmware, "12.3") || FDT.equals(firmware, "12.4") { return 0x180_0000 }
            return nil
        default:
            return nil                      // a chip whose table we have not ported
        }
    }

    /// The version the block reports when it is the part we think it is.
    static func expectedVersion(chip: UInt32) -> UInt32? {
        chip == 0x8103 ? 0xb0090 : nil
    }

    /// Where the ISP's firmware segments end, in the ISP's own address space.
    static func iova(_ adt: ADT) -> UInt64? {
        var node = adt.node(atPath: "/arm-io/isp")
        if node == nil { node = adt.node(atPath: "/arm-io/isp0") }
        guard let node, let segments = adt.property(node, "segment-ranges") else { return nil }
        let count = segments.length / FDTCoprocessor.segmentStride
        guard count > 0 else { return nil }
        let last = count - 1
        guard let iova = segments.u64(at: last * 4 + 1),
              let size = segments.u32(at: last * 8 + 6) else { return nil }
        return iova + UInt64(size)
    }

    /// `(physical, iova, size)`, carving the memory on the first call. nil when
    /// this is a machine or a firmware whose numbers we do not have — and then
    /// the tree says nothing about an ISP heap, which is what m1n1 does too.
    static func region(_ adt: ADT) -> (physical: UInt64, iova: UInt64, size: UInt64)? {
        guard let chosen = adt.node(atPath: "/chosen"),
              let chip = adt.property(chosen, "chip-id")?.u32,
              let firmware = FirmwareVersion.os(adt)?.version,
              let top = addressSpaceTop(chip: chip, firmware: firmware),
              let start = iova(adt), top > start else { return nil }
        let size = top - start
        if let physical = carved { return (physical, start, size) }
        guard let physical = TopOfMemory.carve(size) else { return nil }
        carved = physical
        return (physical, start, size)
    }

    /// For tests, which simulate a boot more than once per process.
    static func forget() { carved = nil }
}

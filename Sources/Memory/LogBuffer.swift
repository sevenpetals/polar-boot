// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The console log, where a payload can read it afterwards.
//
// When a handover goes wrong the machine is gone and so is the console: the
// payload owns the UART and whatever we said last is unrecoverable. m1n1 solves
// that by keeping its console output in a 16 KB ring carved off the top of RAM
// and describing it to the payload as a `phram` MTD device, so a booted system
// can read the log of the thing that booted it. That is worth having for its own
// sake, and it is also the second of the five carvings whose addresses the
// device tree records.
//
// This half is the arithmetic and the ring; `Console` does the writing, because
// it owns the bytes and this module has to stay free of hardware so the carve
// can be tested.

enum LogBuffer {
    /// m1n1's `LOGBUF_SIZE`. One page, which is all the tail anyone reads.
    static let size: UInt64 = 16 * 1024

    nonisolated(unsafe) static private(set) var address: UInt64? = nil

    /// Carve it, once. The second carving, after the ISP's heap — see
    /// `TopOfMemory` for why the order is load-bearing.
    @discardableResult
    static func region() -> (base: UInt64, size: UInt64)? {
        if let address { return (address, size) }
        guard let carved = TopOfMemory.carve(size) else { return nil }
        address = carved
        return (carved, size)
    }

    /// For tests, which simulate a boot more than once per process.
    static func forget() { address = nil }
}

/// The order of the carvings, in one place, because it is the order that decides
/// the addresses and those addresses end up in the device tree. m1n1 does these
/// in exactly this sequence — ISP heap, log buffer, then the GPU's three init
/// data buffers — and a loader that carves the same sizes in the same order
/// reproduces its `/reserved-memory` and its `/memory` span exactly. All five
/// fire on this machine; the two that do not are `sio.c`'s, which needs a `sio`
/// alias this tree has not, and `display.c`'s, which is only for a framebuffer
/// mode change.
///
/// Called once per boot, before any tree is prepared. The machine calls it from
/// `Entry`; the host conformance test calls it to simulate a boot.
enum TopOfMemoryPlan {
    static func carveAll(adt: ADT?) {
        if let adt { _ = ISPHeap.region(adt) }
        LogBuffer.region()
        GPUInitDataRegions.carve()
    }

    static func forget() {
        ISPHeap.forget()
        LogBuffer.forget()
        GPUInitDataRegions.forget()
    }
}

/// The GPU firmware's three init-data buffers, carved but not yet filled.
///
/// They are the last three of m1n1's five top-of-RAM carvings, in its order —
/// `hw-cal-a`, `hw-cal-b`, `globals` — and that order is why our addresses come
/// out where m1n1's did. `ALIGN_UP(size, 16K)` each, which is the size the
/// `reg` in the tree gets; the struct inside is smaller and the rest stays zero,
/// as it does in m1n1's.
///
/// Filling them is `GPUInitData`, and it happens later, from the fixup that
/// knows how to reach the memory. Carving is here because the order lives here.
enum GPUInitDataRegions {
    nonisolated(unsafe) static private(set) var hwDataA: UInt64? = nil
    nonisolated(unsafe) static private(set) var hwDataB: UInt64? = nil
    nonisolated(unsafe) static private(set) var globals: UInt64? = nil

    static var hwDataASize: UInt64 { TopOfMemory.align(UInt64(HWDataALayout.size)) }
    static var hwDataBSize: UInt64 { TopOfMemory.align(UInt64(HWDataBLayout.size)) }
    static var globalsSize: UInt64 { TopOfMemory.align(UInt64(GlobalsLayout.size)) }

    static func carve() {
        if hwDataA == nil { hwDataA = TopOfMemory.carve(hwDataASize) }
        if hwDataB == nil { hwDataB = TopOfMemory.carve(hwDataBSize) }
        if globals == nil { globals = TopOfMemory.carve(globalsSize) }
    }

    static func forget() {
        hwDataA = nil
        hwDataB = nil
        globals = nil
    }
}

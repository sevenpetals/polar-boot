// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// A row of stage marks on the panel, for a machine with no probe attached.
//
// The serial log says how far a boot got; on a Mac whose only cable is the
// charger, the panel is all there is. The animated splash already shows
// *whether* the boot is still printing, but not *where* it stopped, and it
// switches itself off the moment the panel cannot be remapped after the MMU
// comes on — which on a first run looks exactly like a hang. This row is the
// missing half: each stage lights one cell as it completes, a fault paints a
// red bar under the row, and the cells survive the MMU because every store
// is cleaned to the point of coherency afterwards.
//
// Nothing here may ever be the thing that kills a boot. With the MMU on the
// row is drawn only after a software walk shows every page of it mapped, and
// a fault inside a draw cannot re-enter one.

enum BootStrip {
    enum Stage: Int, CaseIterable {
        case panel = 0      // the framebuffer is ours, splash drawn
        case devices        // watchdog, AIC, PMGR discovered (not touched)
        case allocator      // heap and page allocator up
        case carve          // top-of-memory carveouts and the log ring
        case mmu            // yellow before enableIdentityMap, green after, red on failure
        case remap          // the panel mapped non-cacheable through the new tables
        case watchdog       // iBoot's watchdog quietened
        case translate      // translation checks and the scratch page
        case interrupts     // AIC driver initialised
        case monitor        // payloads done, entering the monitor
    }

    static let green: UInt32  = 0x3ddc84
    static let yellow: UInt32 = 0xf5c542
    static let red: UInt32    = 0xe5484d
    static let dim: UInt32    = 0x1c3f5e

    private static let cell = 32
    private static let gap = 12
    private static let margin = 64
    private static let barHeight = 10

    nonisolated(unsafe) private static var drawing = false

    /// The empty row, once the panel exists.
    static func begin() {
        for stage in Stage.allCases { paint(stage.rawValue, dim) }
    }

    static func mark(_ stage: Stage, _ rgb: UInt32 = green) {
        paint(stage.rawValue, rgb)
    }

    /// A red bar under the row: the exception handler ran.
    static func fault() {
        guard let panel = drawable() else { return }
        let width = Stage.allCases.count * (cell + gap) - gap
        let y = panel.height - margin + gap
        draw(panel, x: margin, y: y, width: width, height: barHeight, rgb: red)
    }

    private static func paint(_ index: Int, _ rgb: UInt32) {
        guard let panel = drawable() else { return }
        let x = margin + index * (cell + gap)
        let y = panel.height - margin - cell
        draw(panel, x: x, y: y, width: cell, height: cell, rgb: rgb)
    }

    private static func draw(_ panel: Framebuffer, x: Int, y: Int, width: Int, height: Int, rgb: UInt32) {
        guard !drawing else { return }
        drawing = true
        panel.fill(x: x, y: y, width: width, height: height, rgb: rgb)
        if MMU.isEnabled {
            // Through whatever mapping the identity map gave the panel —
            // write-back cacheable unless `prepare()` has run — so push the
            // lines out; the display controller does not snoop.
            let line: UInt64 = 64
            for row in y..<(y + height) {
                var address = UInt64(panel.base) + UInt64(row * panel.strideBytes + x * 4)
                let end = address + UInt64(width * 4)
                address &= ~(line - 1)
                while address < end {
                    CPU.Cache.cleanToPoC(address)
                    address += line
                }
            }
            CPU.dsb()
        }
        drawing = false
    }

    /// The panel, if a store to the row cannot fault: with the MMU off any
    /// physical address will do, with it on every page under the row must
    /// translate.
    private static func drawable() -> Framebuffer? {
        guard let panel = Framebuffer.current else { return nil }
        guard MMU.isEnabled else { return panel }
        guard let table = MMU.kernelTable else { return nil }
        let top = panel.height - margin - cell
        let bottom = panel.height - margin + gap + barHeight
        var address = UInt64(panel.base) + UInt64(top * panel.strideBytes)
        let end = UInt64(panel.base) + UInt64(bottom * panel.strideBytes)
        address &= ~(Granule16K.pageSize - 1)
        while address < end {
            guard table.translate(VirtualAddress(address)) != nil else { return nil }
            address += Granule16K.pageSize
        }
        return panel
    }
}

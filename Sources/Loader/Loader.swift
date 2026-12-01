// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Payload handoff. Phase 8 (QEMU half): boot an AArch64 Linux Image that a
// transport has already placed in RAM, with a DTB. Nothing comes back.

@_extern(c, "cpu_boot_payload") func cpu_boot_payload(_ entry: UInt64, _ arg: UInt64)

extension LinuxImageHeader {
    func describe() {
        Console.write("  Image     "); Console.writeHex(base.raw)
        Console.write("  size "); Console.writeHex(imageSize)
        Console.write("  text_offset "); Console.writeHex(textOffset, digits: 8); Console.putByte(0x0a)
        Console.write("  flags     "); Console.writeHex(flags, digits: 4)
        Console.write(isBigEndian ? "  BE" : "  LE")
        switch pageSizeCode {
        case 1: Console.write("  4K")
        case 2: Console.write("  16K")
        case 3: Console.write("  64K")
        default: Console.write("  page?")
        }
        Console.writeLine(isRelocatable ? "  relocatable" : "  fixed")
    }
}

enum Loader {
    static let cacheLine: UInt64 = 64

    /// Clean [pa, pa+size) to the point of coherency so a payload running
    /// with caches off sees what we (or a DMA-less loader) wrote.
    static func cleanToPoC(_ pa: PhysicalAddress, size: UInt64) {
        var a = pa.raw & ~(cacheLine - 1)
        let end = pa.raw + size
        while a < end { CPU.Cache.cleanToPoC(a); a += cacheLine }
        CPU.dsb()
    }

    /// Re-emit the DTB with /chosen updated for the initrd, the bootargs and
    /// the panel we were given. Returns the new DTB location (pages come from
    /// the allocator and stay reserved) or nil on failure.
    static func prepareDeviceTree(_ dtb: PhysicalAddress, initrd: (PhysicalAddress, UInt64)?,
                                  bootargs: UnsafeBufferPointer<UInt8>?,
                                  framebuffer: Framebuffer? = nil,
                                  memory: (PhysicalAddress, UInt64)? = nil,
                                  payload: PayloadKind = .linux) -> (PhysicalAddress, UInt64)? {
        guard let fdt0 = FDT(at: dtb.raw) else { return nil }
        let capacity = DeviceTreePreparation.capacity(forTotalSize: fdt0.totalSize,
                                                      bootargs: bootargs?.count ?? 0)
        guard capacity % Int(PageAllocator.pageSize) == 0 else {
            Console.writeLine("boot: the tree buffer is not a whole number of pages"); return nil
        }
        if payload == .freebsd && UInt64(capacity) > FDTFreeBSD.treeWindow {
            Console.writeLine("boot: the tree is bigger than the 2 MiB FreeBSD maps for it"); return nil
        }
        guard let page = allocateTree(pages: UInt64(capacity) / PageAllocator.pageSize,
                                      oneBlock: payload == .freebsd),
              let buffer = UnsafeMutableRawPointer(bitPattern: UInt(page.raw)),
              var builder = FDTBuilder.open(fdt0, into: buffer, capacity: capacity) else {
            Console.writeLine("boot: no room for the device tree"); return nil
        }
        var facts = MachineFacts()
        facts.adt = Platform.adt
        facts.bootargs = bootargs
        facts.bootCPU = CPU.mpidr & 0xff_ffff
        facts.virtualBase = Platform.bootArgs?.virtBase ?? 0
        facts.treeBuffer = (page.raw, UInt64(capacity))
        facts.image = (Platform.imageStart.raw,
                       Platform.imageEnd.raw &- Platform.imageStart.raw)
        if let args = Platform.bootArgs, args.deviceTreeLength > 0 {
            facts.adtRegion = (args.deviceTreePhysical, UInt64(args.deviceTreeLength))
        }
        if let (base, size) = initrd { facts.initrd = (base.raw, size) }
        if let (base, size) = memory { facts.usableRAM = (base.raw, size) }
        facts.liveDevices = DisplayHandoff.runs
        facts.payload = payload
        if let fb = framebuffer {
            facts.panel = FDTFramebuffer.Panel(base: UInt64(fb.base), width: fb.width,
                                               height: fb.height, strideBytes: fb.strideBytes,
                                               depth: fb.depth)
        }
        if let failure = DeviceTreePreparation.apply(&builder, facts: facts,
                                                     environment: HardwareEnvironment()) {
            switch failure {
            case .noSpace: Console.writeLine("boot: the device tree buffer filled up")
            case .missingNode: Console.writeLine("boot: the device tree is missing a node we need")
            case .badPanel: Console.writeLine("boot: odd cells around /chosen; leaving the panel out")
            case .badMemory: Console.writeLine("boot: cannot correct /memory")
            case .bootargsTooLong:
                Console.writeLine("boot: FreeBSD reads 512 bytes of bootargs, \"FreeBSD:\" included")
            }
            return nil
        }
        return (PhysicalAddress(page.raw), UInt64(builder.finish()))
    }

    /// Pages for the tree. FreeBSD maps a single 2 MiB block around x0 to
    /// reach it, so for that payload a run that crosses a 2 MiB boundary is
    /// moved past it: hold the pages up to the boundary, take the run after
    /// them, give the held pages back. First-fit from the hint is what makes
    /// the held pages land exactly there.
    private static func allocateTree(pages: UInt64, oneBlock: Bool) -> PhysicalAddress? {
        guard let first = PageAllocator.allocate(pages: pages) else { return nil }
        let size = pages * PageAllocator.pageSize
        if !oneBlock || FDTFreeBSD.treeFits(base: first.raw, size: size) { return first }
        let block = FDTFreeBSD.treeWindow
        let toBoundary = ((first.raw / block + 1) * block - first.raw) / PageAllocator.pageSize
        PageAllocator.free(first, pages: pages)
        guard let hold = PageAllocator.allocate(pages: toBoundary) else { return nil }
        let moved = PageAllocator.allocate(pages: pages)
        PageAllocator.free(hold, pages: toBoundary)
        guard let tree = moved, FDTFreeBSD.treeFits(base: tree.raw, size: size) else {
            if let tree = moved { PageAllocator.free(tree, pages: pages) }
            return nil
        }
        return tree
    }

    /// What the fixups ask the hardware, and where they complain.
    struct HardwareEnvironment: MachineEnvironment {
        /// The live DART walk. The tree says which IOMMU and which stream; the
        /// ADT says what kind of DART sits at that address, because the tables
        /// are laid out differently per generation.
        func iommuAddress(iommu: UInt64, stream: Int, paddr: UInt64, size: UInt64) -> UInt64? {
            guard let adt = Platform.adt, let armIO = Platform.armIO else { return nil }
            var found: DART? = nil
            DART.forEach(adt, armIO: armIO) { _, _, dart in
                if UInt64(dart.base) == iommu { found = dart; return false }
                return true
            }
            guard let dart = found else { return nil }
            return dart.contiguousMapping(stream: stream, physical: PhysicalAddress(paddr),
                                          size: size)
        }
        /// The fuse block answers 32-bit reads and SErrors on anything else,
        /// which is why this is not a general "read some memory".
        func register32(at address: UInt64) -> UInt32? { Tunables.read32(address) }
        /// iBoot's own region is above the top of usable RAM, so the boot-time
        /// identity map does not cover it. Mapping it is the same thing the
        /// DART walker does to reach page tables the firmware placed.
        func bytes(at address: UInt64, count: Int) -> UnsafeBufferPointer<UInt8>? {
            guard count > 0 else { return nil }
            guard MMU.mapIfNeeded(PhysicalAddress(address), size: UInt64(count)) else { return nil }
            guard let p = UnsafePointer<UInt8>(bitPattern: UInt(address)) else { return nil }
            return UnsafeBufferPointer(start: p, count: count)
        }
        /// The carvings come off the top of RAM, which the boot-time identity
        /// map does cover — but the map is built once from `boot_args` and the
        /// guard page sits below them, so ask rather than assume.
        func writableMemory(at address: UInt64, count: Int) -> UnsafeMutableRawPointer? {
            guard count > 0 else { return nil }
            guard MMU.mapIfNeeded(PhysicalAddress(address), size: UInt64(count)) else { return nil }
            return UnsafeMutableRawPointer(bitPattern: UInt(address))
        }
        /// m1n1's `pmgr_adt_power_enable`. Reading the GPU's identity registers
        /// needs this and nothing else does yet — but it has to be asked for,
        /// not assumed: whether the block happens to be on depends on what ran
        /// before us, and an unpowered read halts the machine.
        func powerOn(_ device: StaticString) -> Bool {
            guard let adt = Platform.adt, let armIO = Platform.armIO,
                  let pmgr = Platform.pmgr,
                  let node = device.withUTF8Buffer({ adt.child(armIO, named: $0) })
            else { return false }
            return pmgr.setPower(adt, node, on: true)
        }
        func note(_ message: StaticString) { Console.writeLine(message) }
        func warn(_ message: StaticString) { Console.write("boot: "); Console.writeLine(message) }
    }

    static func bootLinux(image: PhysicalAddress, dtb: PhysicalAddress,
                          initrd: (PhysicalAddress, UInt64)? = nil,
                          bootargs: UnsafeBufferPointer<UInt8>? = nil,
                          keepWatchdog: Bool = false,
                          editDeviceTree: Bool = true,
                          bringUpPCIe: Bool = true,
                          bringUpUSB: Bool = true,
                          keepFramebuffer: Bool = true,
                          payload: PayloadKind = .linux) -> Bool {
        guard let hdr = LinuxImageHeader(at: image) else {
            Console.writeLine("boot: no ARM64 Image magic at that address"); return false
        }
        guard let fdt0 = DeviceTreeBlob(at: dtb) else {
            Console.writeLine("boot: no FDT magic at that address"); return false
        }
        hdr.describe()
        Console.write("  DTB       "); Console.writeHex(dtb.raw)
        Console.write("  size "); Console.writeHex(fdt0.totalSize, digits: 8); Console.putByte(0x0a)
        if let (start, len) = initrd {
            Console.write("  initrd    "); Console.writeHex(start.raw)
            Console.write("  size "); Console.writeHex(len, digits: 8); Console.putByte(0x0a)
        }
        // Keep the allocator away from everything the payload occupies.
        PageAllocator.reserve(image, size: hdr.imageSize)
        PageAllocator.reserve(dtb, size: fdt0.totalSize)
        if let (start, len) = initrd { PageAllocator.reserve(start, size: len) }

        // A payload that is handed the panel can keep drawing on it; without
        // the node it gets a black screen the moment we stop scanning out.
        // But a payload's own framebuffer handling can choke on it: FreeBSD's
        // EFI loader takes a synchronous external abort reading the GOP for a
        // panel above the top of usable RAM (t8152, esr 0xbe0204d1). With a
        // serial console the node is optional, so `boot nofb` leaves it out.
        let panel = keepFramebuffer ? (Framebuffer.current ?? Framebuffer.discover()) : nil
        if let fb = panel {
            Console.write("  panel     "); Console.writeHex(UInt64(fb.base), digits: 10)
            Console.write("  "); Console.writeDecimal(UInt64(fb.width))
            Console.write(" x "); Console.writeDecimal(UInt64(fb.height)); Console.putByte(0x0a)
        }

        var dtb = dtb
        var dtbSize = fdt0.totalSize
        // What is left after anything carved off the top — `TopOfMemory` owns
        // the answer, and it is nil unless iBoot told us where RAM is.
        let memory = TopOfMemory.usableRAM.map { (PhysicalAddress($0.base), $0.size) }
        if !editDeviceTree {
            Console.writeLine("  DTB       handed over as it is, with none of our edits")
        } else if initrd != nil || (bootargs?.count ?? 0) > 0 || panel != nil || memory != nil
                    || payload == .freebsd {
            guard let (nd, ns) = prepareDeviceTree(dtb, initrd: initrd, bootargs: bootargs,
                                                   framebuffer: panel, memory: memory,
                                                   payload: payload) else { return false }
            dtb = nd; dtbSize = ns
            Console.write("  DTB'      "); Console.writeHex(dtb.raw)
            Console.write("  size "); Console.writeHex(dtbSize, digits: 8); Console.writeLine("  (chosen updated)")
        }
        guard let fdt = DeviceTreeBlob(at: dtb) else { Console.writeLine("boot: rebuilt DTB is invalid"); return false }

        if hdr.isBigEndian { Console.writeLine("boot: big-endian kernels not supported"); return false }
        if !image.isAligned(to: 0x20_0000) {
            Console.writeLine("boot: Image must be 2 MB aligned"); return false
        }
        if !hdr.isRelocatable && hdr.textOffset != image.raw & 0x1f_ffff {
            Console.writeLine("boot: Image base does not honour text_offset"); return false
        }
        let ramEnd = Platform.ramBase + Platform.ramSize
        if hdr.end.raw > ramEnd.raw || dtb.raw + fdt.totalSize > ramEnd.raw {
            Console.writeLine("boot: payload does not fit in RAM"); return false
        }
        if !(dtb.raw + fdt.totalSize <= image.raw || dtb.raw >= hdr.end.raw) {
            Console.writeLine("boot: DTB overlaps the Image"); return false
        }
        // FreeBSD's locore says neither of these if they are wrong; it just
        // builds page tables that do not cover what it then touches.
        if payload == .freebsd {
            if !FDTFreeBSD.kernelFits(base: image.raw, end: hdr.end.raw) {
                Console.writeLine("boot: a FreeBSD kernel must not cross a 1 GiB boundary"); return false
            }
            if !FDTFreeBSD.treeFits(base: dtb.raw, size: UInt64(fdt.totalSize)) {
                Console.writeLine("boot: a FreeBSD kernel maps its tree as one 2 MiB block; this one crosses it")
                return false
            }
            Console.writeLine("  payload   FreeBSD (no-map reservations, FreeBSD: bootargs)")
        }

        // m1n1's `pcie_init`, the one piece of its pre-jump hardware setup a
        // kernel cannot do without: neither Linux's nor FreeBSD's Apple PCIe
        // driver powers the root complex, applies the tunables or releases
        // PERST — they expect the firmware to have done it. Without this the
        // kernel enumerates nothing and Wi-Fi never attaches. Quiet where
        // there is no Apple tree; idempotent after `pcie init`.
        if bringUpPCIe, Platform.adt != nil {
            if !PCIe.bringUp() { Console.writeLine("boot: PCIe not brought up; the kernel will find no devices") }
        }

        // The USB-C fabric, the same contract as PCIe: U-Boot's and the
        // kernel's dwc3/atcphy/dart drivers read these blocks but never power
        // them. On t8142 they came up clock-gated, so U-Boot's `starting USB`
        // took a synchronous external abort on dart-usb0. m1n1 powers them
        // before boot; so do we, addressed by ADT node so a probe (or a USB
        // disk) enumerates.
        // Before the host-mode bring-up below re-resets the same cores.
        USBGadget.stop()
        if bringUpUSB, Platform.adt != nil {
            let n = USB.powerFabric()
            Console.write("boot: USB fabric "); Console.writeDecimal(UInt64(n)); Console.writeLine(" node(s) powered")
            // Wake the ATC PHY: iBoot leaves its core asleep on t8142, and
            // until its microcontroller runs the USB2 PHY has no clock and the
            // dwc3 controller never becomes ready (xHCI CNR stuck). No-op on a
            // SoC without this PHY. Must run after powerFabric.
            let a = ATCPHY.bringUpAll()
            Console.write("boot: ATC PHY "); Console.writeDecimal(UInt64(a)); Console.writeLine(" port(s) up")
            // Power alone leaves the dwc3 unclocked ("not a DesignWare USB3 DRD
            // Core" in U-Boot); the USB2 PHY has to be brought up too. Must run
            // after powerFabric — the PHY registers sit behind those domains.
            let p = USB.bringUpPHY()
            Console.write("boot: USB2 PHY "); Console.writeDecimal(UInt64(p)); Console.writeLine(" port(s) up")
        }

        // The MTP's own boot touches MMIO through its access filter. Apply
        // its ADT permissions before the payload can start the coprocessor.
        guard MTPAccess.prepare() else { return false }

        // A Linux payload will not pet it, so it goes off by default; a
        // payload that knows about it (ours, booted as someone else's) would
        // rather keep the insurance across the jump.
        if !keepWatchdog { Platform.watchdog?.disable() }
        #if SPLASH_ANIMATION
        SplashAnimation.stop()                     // the panel is the kernel's now
        #endif
        Console.writeLine("boot: cleaning caches")
        cleanToPoC(image, size: hdr.imageSize)
        cleanToPoC(dtb, size: fdt.totalSize)
        if let (start, len) = initrd { cleanToPoC(start, size: len) }
        Console.write("boot: jumping to "); Console.writeHex(hdr.entry.raw)
        Console.write(" at EL"); Console.writeDecimal(CPU.currentEL.rawValue)
        Console.writeLine(", x0 = DTB, MMU off")
        Console.flush()
        cpu_boot_payload(hdr.entry.raw, dtb.raw)
        return true                                // unreachable
    }
}

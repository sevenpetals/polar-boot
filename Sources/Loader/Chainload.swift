// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Handing the machine to a peer bootloader, the way m1n1's stage 1 hands it
// to us.
//
// This is not `bootLinux` with a different argument, and the difference is the
// whole point. A Linux payload is given a **device tree**, which it reads as
// the truth about the machine. A peer bootloader is given **boot_args** — the
// pointer iBoot left in x0 — and works the machine out for itself.
//
// Hand the wrong one over and nothing looks wrong. `Platform.discover`
// (`Sources/Boot/Platform.swift`) tries `FDT(at:)` first and only falls back to
// `BootArgs`, so a polar-boot handed a DTB on Apple hardware comes up happily
// down the QEMU path: no ADT, no arm-io, no PMGR, a guessed UART. It boots, it
// prints a banner, and everything it then says about the machine is wrong.
// That is why this exists as its own command rather than a flag on `boot`.
//
// What the target is entitled to assume, which is exactly m1n1's contract:
//
//   x0 = physical address of boot_args, x1-x3 = 0
//   MMU off, caches off, our dirty lines already flushed to memory
//   interrupts masked, running at the EL we were running at
//
// Entry is at the **start** of the image by default, which is the AArch64
// Linux boot protocol and always correct. The offset is a parameter because
// m1n1's stage 1 does not offer the choice — `src/chainload.c` hardcodes
// `next_stage.args[4] = new_base + 0x800` — so `chainload <addr> entry 0x800`
// is how we prove an image survives that entry without writing it to the ESP
// first.

extension Loader {
    /// m1n1 stage 1's fixed entry offset into a stage 2. Not a choice it makes.
    static let m1n1StageEntryOffset: UInt64 = 0x800

    /// Jump to another bare-metal image already in RAM, passing our boot_args.
    ///
    /// Returns false on refusal; on success nothing comes back.
    static func chainload(image: PhysicalAddress, entryOffset: UInt64 = 0,
                          keepWatchdog: Bool = true) -> Bool {
        // The one thing we cannot substitute. On QEMU there are no boot_args
        // and nothing sensible to invent, so say so rather than pass zero and
        // let the target guess.
        guard let args = Platform.bootArgs else {
            Console.writeLine("chainload: no boot_args — we were not started by iBoot or m1n1.")
            Console.writeLine("           There is nothing to hand over; use 'boot' for a Linux Image.")
            return false
        }
        let argsPA = UInt64(UInt(bitPattern: args.base))

        // The Mach-O wrapper has no Image magic, and handing it over is the
        // documented way to make this machine look hung: the target executes
        // whatever the header's first word happens to be. Cheap to catch here.
        guard let hdr = LinuxImageHeader(at: image) else {
            Console.writeLine("chainload: no ARM64 Image magic at that address.")
            Console.writeLine("           Hand over the .bin, never the .macho.")
            return false
        }
        guard image.isAligned(to: 0x20_0000) else {
            Console.writeLine("chainload: image must be 2 MB aligned"); return false
        }
        // A relocatable image carries its own fixups and runs from here; one
        // that does not would have to be moved, and we do not move it.
        guard hdr.isRelocatable || hdr.textOffset == image.raw & 0x1f_ffff else {
            Console.writeLine("chainload: image is not relocatable and is not at its text_offset")
            return false
        }
        guard !hdr.isBigEndian else {
            Console.writeLine("chainload: big-endian images not supported"); return false
        }
        guard entryOffset < hdr.imageSize else {
            Console.writeLine("chainload: entry offset is past the end of the image"); return false
        }
        let ramEnd = Platform.ramBase.raw + Platform.ramSize
        guard hdr.end.raw > image.raw, hdr.end.raw <= ramEnd else {
            Console.writeLine("chainload: image does not fit in RAM"); return false
        }
        // Jumping into the middle of ourselves is not a hand-over. `load`
        // already refuses to land here, so this only catches a hand-typed
        // address.
        guard hdr.end.raw <= Platform.imageStart.raw || image.raw >= Platform.imageEnd.raw else {
            Console.writeLine("chainload: that overlaps the running image"); return false
        }
        // boot_args and the ADT it points at have to survive the jump — the
        // target reads them before it does anything else.
        guard argsPA < image.raw || argsPA >= hdr.end.raw else {
            Console.writeLine("chainload: that would overwrite boot_args"); return false
        }
        let adtPA = args.deviceTreePhysical
        let adtLen = UInt64(args.deviceTreeLength)
        if adtLen > 0 {
            guard adtPA + adtLen <= image.raw || adtPA >= hdr.end.raw else {
                Console.writeLine("chainload: that would overwrite Apple's device tree"); return false
            }
        }

        hdr.describe()
        Console.write("  boot_args "); Console.writeHex(argsPA)
        Console.write("  ADT "); Console.writeHex(adtPA)
        Console.write("  size "); Console.writeHex(adtLen, digits: 8); Console.putByte(0x0a)

        // The target pets the watchdog if it is one of ours; if it is not,
        // leaving it armed means the machine reboots instead of sitting dead,
        // which on a rig nobody is standing next to is the better failure.
        if !keepWatchdog { Platform.watchdog?.disable() }

        // The next image owns the controller and the DART stream from here;
        // a gadget still running would DMA into memory it now owns.
        USBGadget.stop()

        Console.writeLine("chainload: cleaning caches")
        cleanToPoC(image, size: hdr.imageSize)

        let entry = image.raw &+ entryOffset
        Console.write("chainload: jumping to "); Console.writeHex(entry)
        if entryOffset != 0 {
            Console.write(" (+"); Console.writeHex(entryOffset, digits: 4); Console.write(")")
        }
        Console.write(" at EL"); Console.writeDecimal(CPU.currentEL.rawValue)
        Console.writeLine(", x0 = boot_args, MMU off")
        Console.flush()
        cpu_boot_payload(entry, argsPA)
        return true                                // unreachable
    }
}

// Booting what came appended to us, which is what a stage 2 on the ESP is for.
//
// m1n1's `payload_run()` in one sentence: walk the appended region, keep the
// kernel and the one device tree that names this machine, and if both turned up,
// boot them. Otherwise carry on and give somebody a prompt.
//
// The tree is chosen by name, not by position, because one boot.bin is expected
// to carry trees for several machines — that is how Asahi ships a single image
// for every Mac. m1n1 builds `"apple," + lowercase(target-type)` from Apple's
// own tree and looks for it in the root's `compatible` list. There is no String
// here to build that with, so it is done as a comparison instead.
extension Loader {
    /// What the appended region turned out to hold.
    struct AppendedPayloads {
        var kernel: PhysicalAddress? = nil
        var tree: PhysicalAddress? = nil
        /// A tree was appended, but for some other machine. Worth saying: it is
        /// the difference between "you forgot the tree" and "you shipped the
        /// wrong one", and both end up at the same prompt.
        var treesForOtherMachines = 0
        var variables = 0
        /// `usb=0` / `pcie=0` appended variables: skip that pre-jump bring-up.
        /// The USB one matters on t8142: our partial bring-up (fabric powered,
        /// USB2 PHY up, ATC PHY still asleep) leaves both dwc3 with CNR stuck,
        /// FreeBSD's xhci then fails "Controller reset timeout" and the boot dies
        /// right after "Enabling LSE atomics" (2026-09-22). Under m1n1, which
        /// does not do this, the same kernel reaches userland.
        var bringUpUSB = true
        var bringUpPCIe = true
        /// `monitor=1`: do not boot what is appended at startup; stay at the
        /// monitor so the console can run tests, and boot it later with
        /// `payloads boot`. For an enrolled image on a machine with no proxy.
        var stayInMonitor = false
        /// `gadget=<n>`: start the USB console gadget on usb-drd<n> at boot,
        /// before the prompt — an enrolled image then needs no UART at all.
        var gadgetPort: Int? = nil
        /// On M6, try HDMI and USB-C DP before the payload by default.
        /// Explicit hdmi=0 / dp=0 opt out for diagnosis. The monitor entry
        /// points guard the SoC, so other machines do not touch this hardware.
        var displays = DisplayBootPolicy()
        var lightHDMI: Bool { displays.hdmi }
        var lightDP: Bool { displays.dp }
        /// `payload=freebsd`: the appended kernel is FreeBSD's `kernel.bin`,
        /// booted with no U-Boot and no loader in between, so the tree is
        /// prepared the way that kernel reads it (`FDTFreeBSD`). Its command
        /// line is whatever the appended tree's `/chosen/bootargs` says, which
        /// therefore has to start with `FreeBSD:`.
        var payload = PayloadKind.linux
        /// One past the last byte anything appended occupies, or 0 for nothing.
        ///
        /// This is not a nicety. The page allocator puts its bitmap at the first
        /// free page after the image — which is exactly where the payloads are —
        /// so without this the first thing a stage 2 does is allocate over the
        /// kernel it was about to boot. It did, and the symptom was a machine
        /// that came up to a prompt with nothing appended to it.
        var extent: UInt64 = 0

        var bootable: Bool { kernel != nil && tree != nil }
    }

    /// How far what is appended reaches, and nothing else: the call made
    /// before the MMU is on, where memory is Device-nGnRnE and any unaligned
    /// access is an alignment fault. `PayloadScan` reads a byte at a time, and
    /// so must everything around it. This used to be `appendedPayloads` with
    /// the tree parsing switched off, and that was not enough: building an
    /// `AppendedPayloads` let the optimizer zero two of its neighbouring
    /// `Bool`s with one halfword store at an odd offset (`sturh wzr,
    /// [sp, #0x41]`), and every boot died there, under QEMU from the day
    /// `hdmi=1` and `dp=1` grew the struct. One integer has no neighbours.
    static func appendedExtent() -> UInt64 {
        guard let region = appendedRegion() else { return 0 }
        var extent: UInt64 = 0
        _ = PayloadScan.walk(region) { extent = reach(of: $0, after: extent) }
        return extent
    }

    /// From the end of our image to the end of RAM: nothing records how long
    /// the appended region is — m1n1 does not bound it either and relies on the
    /// terminator, which `Tools/padimage.py` supplies for free by zero-filling
    /// to image_size.
    private static func appendedRegion() -> UnsafeRawBufferPointer? {
        let start = Platform.imageEnd.raw
        let ramEnd = Platform.ramBase.raw + Platform.ramSize
        guard start < ramEnd, let base = UnsafeRawPointer(bitPattern: UInt(start)) else {
            return nil
        }
        return UnsafeRawBufferPointer(start: base, count: Int(ramEnd - start))
    }

    /// One past the last byte `item` occupies, given how far the ones before
    /// it reached.
    private static func reach(of item: Payload, after sofar: UInt64) -> UInt64 {
        switch item {
        case .variable(let v):
            return UInt64(UInt(bitPattern: v.baseAddress!)) + UInt64(v.count) + 1
        case .deviceTree(let t):
            return UInt64(UInt(bitPattern: t.baseAddress!)) + UInt64(t.count)
        case .kernel(let k):
            // An in-line kernel runs to the end of the region, so the slice
            // says nothing useful about its length. Its header does, and
            // `image_size` is the memory it needs rather than the bytes it
            // occupies — which is the number to keep the allocator out of.
            guard let size = PayloadScan.imageSize(k) else { return sofar }
            return UInt64(UInt(bitPattern: k.baseAddress!)) + size
        case .initramfs(let c):
            // Nothing consumes one yet. A cpio wrapped in m1n1's header has a
            // length; a bare one does not, and we do not invent one.
            return max(sofar, UInt64(UInt(bitPattern: c.baseAddress!)))
        }
    }

    /// Scan what is appended to our own image and report it. Reads only, and
    /// only once the MMU is on: it parses each device tree to see which
    /// machine it names, and `FDT`'s `loadUnaligned` reads are alignment
    /// faults on Device memory. Before that, `appendedExtent`.
    static func appendedPayloads(announce: Bool) -> AppendedPayloads {
        var found = AppendedPayloads()
        guard let region = appendedRegion() else { return found }
        let target = Platform.adt.flatMap { $0.property($0.root, "target-type")?.string }

        _ = PayloadScan.walk(region) { item in
            found.extent = reach(of: item, after: found.extent)
            switch item {
            case .variable(let v):
                found.variables += 1
                if isVariable(v, "usb=0") { found.bringUpUSB = false }
                if isVariable(v, "pcie=0") { found.bringUpPCIe = false }
                if isVariable(v, "monitor=1") { found.stayInMonitor = true }
                found.displays.consume(v)
                if isVariable(v, "payload=freebsd") { found.payload = .freebsd }
                if v.count == 8, isPrefix(v, "gadget="), v[7] >= 0x30, v[7] <= 0x39 {
                    found.gadgetPort = Int(v[7] - 0x30)
                }
                if announce {
                    Console.write("payload: ")
                    Console.write(UnsafeBufferPointer(start: v.baseAddress!
                        .assumingMemoryBound(to: UInt8.self), count: v.count))
                    Console.putByte(0x0a)
                }
            case .deviceTree(let t):
                let at = UInt64(UInt(bitPattern: t.baseAddress!))
                guard let fdt = FDT(at: at) else { return }
                if let target, namesMachine(fdt, target: target) {
                    // The first matching tree wins, as in m1n1.
                    if found.tree == nil { found.tree = PhysicalAddress(at) }
                } else {
                    found.treesForOtherMachines += 1
                }
            case .kernel(let k):
                found.kernel = PhysicalAddress(UInt64(UInt(bitPattern: k.baseAddress!)))
            case .initramfs:
                break
            }
        }
        return found
    }

    /// Boot the appended kernel with the appended tree, if both are there.
    ///
    /// Returns false when there is nothing to boot, which is the normal case for
    /// an image handed over by a probe — the caller then falls through to the
    /// monitor. Nothing comes back from a true.
    @discardableResult
    static func bootAppendedPayloads(force: Bool = false) -> Bool {
        let found = appendedPayloads(announce: true)
        if found.stayInMonitor && !force {
            Console.writeLine("payload: monitor=1, staying at the monitor (`payloads boot` boots it)")
            return false
        }
        guard found.bootable, let kernel = found.kernel, let tree = found.tree else {
            if found.kernel != nil {
                Console.write("payload: a kernel is appended but no device tree for this machine")
                if found.treesForOtherMachines > 0 {
                    Console.write(" (")
                    Console.writeDecimal(UInt64(found.treesForOtherMachines))
                    Console.write(" for other machines)")
                }
                Console.putByte(0x0a)
            } else if found.tree != nil {
                Console.writeLine("payload: a device tree is appended but no kernel")
            }
            return false
        }
        // An appended kernel starts wherever the item before it ended, so it is
        // never 2 MB aligned and the Linux boot protocol requires that it is.
        // m1n1 has the same problem and solves it the same way: copy. Its
        // `load_kernel` does `memcpy` to a `KERNEL_ALIGN`ed heap block whenever
        // the in-line address is not aligned, which for an in-line payload is
        // always.
        guard let aligned = copyAligned(kernel) else {
            Console.writeLine("payload: no room to align the appended kernel")
            return false
        }
        Console.writeLine("payload: booting what was appended to this image")
        // The watchdog goes off, which is `bootLinux`'s default and what m1n1
        // does (`wdt_disable()`, src/main.c:161). Leaving it armed as insurance
        // against a payload that never reaches its console sounds prudent and
        // is not: an OS is not going to pet it either, so the machine reboots
        // half a minute into a perfectly good boot. Measured — FreeBSD reached
        // userland and then reset, three times in a ninety-second capture.
        if !found.bringUpUSB { Console.writeLine("payload: usb=0 -- leaving the USB fabric as iBoot left it") }
        if !found.bringUpPCIe { Console.writeLine("payload: pcie=0 -- leaving PCIe as iBoot left it") }
        if found.payload == .freebsd { Console.writeLine("payload: payload=freebsd -- booting the kernel directly") }
        return bootLinux(image: aligned, dtb: tree,
                         bringUpPCIe: found.bringUpPCIe, bringUpUSB: found.bringUpUSB,
                         payload: found.payload)
    }

    private static func isPrefix(_ v: UnsafeRawBufferPointer, _ literal: StaticString) -> Bool {
        guard v.count >= literal.utf8CodeUnitCount else { return false }
        let bytes = literal.utf8Start
        for i in 0..<literal.utf8CodeUnitCount where v[i] != bytes[i] { return false }
        return true
    }

    /// `name=value` slice equals this literal, byte for byte.
    private static func isVariable(_ v: UnsafeRawBufferPointer, _ literal: StaticString) -> Bool {
        guard v.count == literal.utf8CodeUnitCount else { return false }
        let bytes = literal.utf8Start
        for i in 0..<v.count where v[i] != bytes[i] { return false }
        return true
    }

    /// Copy an Image to a 2 MB-aligned home. `image_size` is what gets copied,
    /// as in m1n1 — an in-line kernel has no file length to use instead, and
    /// the header's figure covers everything the payload will occupy.
    private static func copyAligned(_ source: PhysicalAddress) -> PhysicalAddress? {
        guard let hdr = LinuxImageHeader(at: source) else { return nil }
        if source.isAligned(to: 0x20_0000) { return source }

        let alignment: UInt64 = 0x20_0000
        // The allocator hands out 16 KB pages and has no aligned variant, so
        // take enough to guarantee an aligned window inside it. The slack is at
        // most 2 MB, once, on a machine with gigabytes.
        let pageSize = PageAllocator.pageSize
        let pages = (hdr.imageSize + alignment + pageSize - 1) / pageSize
        guard let raw = PageAllocator.allocate(pages: pages) else { return nil }
        let destination = PhysicalAddress(raw.raw).alignedUp(to: alignment)

        let ramEnd = Platform.ramBase.raw + Platform.ramSize
        // Reading `image_size` bytes runs a little past the file, because .bss
        // is counted in it and was never written. That is what m1n1 copies too;
        // only the bound matters.
        let available = ramEnd > source.raw ? ramEnd - source.raw : 0
        let count = hdr.imageSize < available ? hdr.imageSize : available
        guard let from = UnsafeRawPointer(bitPattern: UInt(source.raw)),
              let to = UnsafeMutableRawPointer(bitPattern: UInt(destination.raw)) else {
            return nil
        }
        to.copyMemory(from: from, byteCount: Int(count))

        Console.write("payload: kernel copied to "); Console.writeHex(destination.raw)
        Console.write(" for 2 MB alignment, "); Console.writeHex(count, digits: 8)
        Console.writeLine(" bytes")
        return destination
    }

    /// Does this tree name this machine? m1n1's `expect_compatible` is
    /// `"apple," + lowercase(target-type)`, matched against the root's
    /// `compatible` list — which is NUL-separated, so every entry is checked.
    static func namesMachine(_ fdt: FDT, target: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let compatible = fdt.property(fdt.root, "compatible") else { return false }
        let bytes = compatible.bytes
        var at = 0
        while at < bytes.count {
            var end = at
            while end < bytes.count, bytes[end] != 0 { end += 1 }
            if isAppleTarget(bytes, from: at, to: end, target: target) { return true }
            at = end + 1
        }
        return false
    }

    /// `apple,<target>`, with the target compared case-insensitively — Apple's
    /// tree says `J313` and the device tree says `j313`.
    private static func isAppleTarget(_ s: UnsafeBufferPointer<UInt8>, from: Int, to: Int,
                                      target: UnsafeBufferPointer<UInt8>) -> Bool {
        let prefix: StaticString = "apple,"
        return prefix.withUTF8Buffer { p in
            guard to - from == p.count + target.count else { return false }
            for i in 0..<p.count where s[from + i] != p[i] { return false }
            for i in 0..<target.count {
                if lowercase(s[from + p.count + i]) != lowercase(target[i]) { return false }
            }
            return true
        }
    }

    private static func lowercase(_ c: UInt8) -> UInt8 {
        (c >= 0x41 && c <= 0x5a) ? c + 0x20 : c
    }
}

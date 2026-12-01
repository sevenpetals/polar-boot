// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Everything the device-tree fixups need to know about the machine, read
// before the first edit.
//
// On the machine these are reads of boot_args, the ADT, Platform and
// Framebuffer. On the host they are a recorded fixture. Keeping them plain
// values is what lets the same fixup sequence run in both places: nothing in
// here decides anything, so there is nothing in here to get wrong untested.

/// Who the tree is for. Linux, and U-Boot in front of anything, read the tree
/// the way m1n1 writes it; a FreeBSD kernel booted directly does not (see
/// `FDTFreeBSD`).
enum PayloadKind {
    case linux
    case freebsd
}

struct MachineFacts {
    /// Apple's own tree, wherever it is mapped. Most fixups read it.
    var adt: ADT?
    /// What iBoot says is usable, which is not what a carried tree claims.
    var usableRAM: (base: UInt64, size: UInt64)?
    var panel: FDTFramebuffer.Panel?
    var initrd: (base: UInt64, size: UInt64)?
    var bootargs: UnsafeBufferPointer<UInt8>?
    /// The affinity bits of the core we are running on. Every other CPU in
    /// the tree is one nobody started.
    var bootCPU: UInt64 = 0
    /// `boot_args.virt_base`, the kernel virtual base iBoot picked. Only the
    /// KASLR seed wants it, and only to stir into iBoot's entropy.
    var virtualBase: UInt64 = 0
    /// Where the tree is being built and how much room it has. Reserved whole,
    /// capacity and all, because a payload may edit it in place. Only the
    /// machine knows these, so the host tests leave them out and cover the
    /// reservations directly.
    var treeBuffer: (base: UInt64, size: UInt64)?
    /// Us, still running while the payload starts.
    var image: (base: UInt64, size: UInt64)?
    /// Where Apple's own tree is and how long, so a payload can be told to
    /// expose it. `adt` above is the parsed reader; this is the memory.
    var adtRegion: (base: UInt64, size: UInt64)?
    /// Memory a coprocessor still reads and writes after we jump: a lit
    /// display's DCP keeps scanning out, and its DART tables, rings and
    /// buffers live in pages we allocated. Empty unless a display was lit.
    var liveDevices: [(base: UInt64, size: UInt64)] = []
    /// Who reads the tree once we jump.
    var payload: PayloadKind = .linux

    init(adt: ADT? = nil,
         usableRAM: (base: UInt64, size: UInt64)? = nil,
         panel: FDTFramebuffer.Panel? = nil,
         initrd: (base: UInt64, size: UInt64)? = nil,
         bootargs: UnsafeBufferPointer<UInt8>? = nil,
         bootCPU: UInt64 = 0,
         virtualBase: UInt64 = 0,
         treeBuffer: (base: UInt64, size: UInt64)? = nil,
         image: (base: UInt64, size: UInt64)? = nil,
         adtRegion: (base: UInt64, size: UInt64)? = nil) {
        self.adt = adt
        self.usableRAM = usableRAM
        self.panel = panel
        self.initrd = initrd
        self.bootargs = bootargs
        self.bootCPU = bootCPU
        self.virtualBase = virtualBase
        self.treeBuffer = treeBuffer
        self.image = image
        self.adtRegion = adtRegion
    }
}

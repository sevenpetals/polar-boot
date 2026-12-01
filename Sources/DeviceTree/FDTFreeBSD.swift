// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// What FreeBSD's arm64 kernel needs from the tree when we boot it directly,
// with no U-Boot and no loader.efi in between.
//
// GENERIC carries `options LINUX_BOOT_ABI`, so `kernel.bin` takes the same
// handover a Linux Image does: an FDT in x0, MMU off. What it does with that
// tree is not what Linux does, and the two differences are the ones U-Boot
// used to paper over for us:
//
// - It never reads `/memreserve/`. Without an EFI memory map, `initarm` takes
//   `/memory` and excludes only `/reserved-memory` children that are `no-map`
//   (`fdt_foreach_reserved_mem`, sys/dev/fdt/fdt_common.c). Under U-Boot our
//   `/memreserve/` entries became EFI reservations; booted directly, the tree
//   buffer, our own image and a lit display's DCP pages would be handed to
//   the allocator. So in this mode every `/memreserve/` entry is mirrored as a
//   `no-map` node, and the entry itself stays for anyone who does read it.
// - It reads `/chosen/bootargs` only when the string starts with `FreeBSD:`
//   (`CMDLINE_GUARD`, sys/arm64/arm64/machdep_boot.c), and only the first 512
//   bytes of it (`LBABI_MAX_COMMAND_LINE`). With no loader.conf, that string
//   is the only place tunables can come from, so a cut-off one is refused
//   rather than handed over.
//
// And two layout rules from locore.S that fail with no message at all: the
// kernel must be 2 MiB aligned and must not cross a 1 GiB boundary, and the
// tree is reached through a single 2 MiB block mapped around x0, so it must
// not cross a 2 MiB boundary either.

enum FDTFreeBSD {
    static let commandLineGuard: StaticString = "FreeBSD:"
    /// `LBABI_MAX_COMMAND_LINE`: the kernel copies this many bytes of the
    /// property and terminates them itself, guard included.
    static let maxCommandLine = 512

    static let kernelAlignment: UInt64 = 2 << 20
    static let kernelWindow: UInt64 = 1 << 30
    static let treeWindow: UInt64 = 2 << 20

    enum Outcome: Equatable {
        case ok
        case noSpace
        case tooLong
    }

    /// The `FreeBSD:` guard, matched the way the kernel does: ignoring case.
    static func hasGuard(_ args: UnsafeBufferPointer<UInt8>) -> Bool {
        let guardBytes = FDT.buf(commandLineGuard)
        guard args.count >= guardBytes.count else { return false }
        for i in 0..<guardBytes.count where lower(args[i]) != lower(guardBytes[i]) { return false }
        return true
    }

    /// `/chosen/bootargs`, with the guard in front unless it is already there.
    static func setBootargs(_ builder: inout FDTBuilder, _ chosen: FDTBuilder.NodeRef,
                            _ args: UnsafeBufferPointer<UInt8>) -> Outcome {
        let name = FDT.buf("bootargs")
        if hasGuard(args) {
            guard args.count <= maxCommandLine else { return .tooLong }
            return builder.setString(chosen, name, args) ? .ok : .noSpace
        }
        let guardBytes = FDT.buf(commandLineGuard)
        guard guardBytes.count + args.count <= maxCommandLine else { return .tooLong }
        return builder.setProperty(chosen, name, guardBytes)
            && builder.appendString(chosen, name, args) ? .ok : .noSpace
    }

    /// Every `/memreserve/` entry again as `/reserved-memory/memreserve@<addr>`,
    /// `no-map`. Creates `/reserved-memory` with the root's cells if the tree
    /// has none.
    static func mirrorReservations(_ builder: inout FDTBuilder) -> Bool {
        var regions: [(base: UInt64, size: UInt64)] = []
        builder.view.forEachReservation { base, size in
            if size > 0 { regions.append((base, size)) }
        }
        guard !regions.isEmpty else { return true }

        let created = builder.view.node(atPath: "/reserved-memory") == nil
        guard let parent = builder.node(.path(FDT.buf("/reserved-memory"))) else { return false }
        defer { builder.release(parent) }
        if created {
            let root = builder.view.cells(of: builder.view.root)
            guard builder.setU32(parent, FDT.buf("#address-cells"), UInt32(root.address)),
                  builder.setU32(parent, FDT.buf("#size-cells"), UInt32(root.size)),
                  builder.setEmpty(parent, FDT.buf("ranges")) else { return false }
        }
        // The kernel reads a child's `reg` with `/reserved-memory`'s own cells.
        guard let parentNode = builder.view.node(atPath: "/reserved-memory") else { return false }
        let cells = builder.view.cells(of: parentNode)

        for region in regions {
            var name = NameBuffer("memreserve@")
            name.appendHex(region.base)
            guard let node = name.withBuffer({ builder.subnodeOrAdd(parent, named: $0) }) else {
                return false
            }
            let ok = builder.setRegPair(node, FDT.buf("reg"), address: region.base,
                                        size: region.size, cells: cells)
                && builder.setEmpty(node, FDT.buf("no-map"))
            builder.release(node)
            guard ok else { return false }
        }
        return true
    }

    /// locore.S: loaded on a 2 MiB boundary, and the whole image inside one
    /// 1 GiB block.
    static func kernelFits(base: UInt64, end: UInt64) -> Bool {
        guard end > base, base % kernelAlignment == 0 else { return false }
        return base / kernelWindow == (end - 1) / kernelWindow
    }

    /// locore.S maps one 2 MiB block around x0 for the tree.
    static func treeFits(base: UInt64, size: UInt64) -> Bool {
        guard size > 0 else { return false }
        return base / treeWindow == (base + size - 1) / treeWindow
    }

    private static func lower(_ c: UInt8) -> UInt8 {
        c >= UInt8(ascii: "A") && c <= UInt8(ascii: "Z") ? c + 32 : c
    }
}

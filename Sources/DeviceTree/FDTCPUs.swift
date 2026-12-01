// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The CPUs a payload is told about.
//
// A carried tree describes every core the SoC has. Only the ones a loader
// actually started can be used, and the way the tree says "started" is
// `cpu-release-addr`: a spin-table address the core is parked on. m1n1 fills
// that in for the cores it woke and deletes the nodes of the ones it did not,
// because a node with `enable-method = "spin-table"` and a release address of
// zero is an invitation for an OS to write to physical zero and wait forever.
//
// We start no secondaries yet, so every core but the boot CPU goes. What has
// to go with them: their entries in `/cpus/cpu-map`, whose `core%d` and
// `cluster%d` names have to stay contiguous, and their phandles wherever the
// interrupt controller lists affinities.
//
// Pure logic over `FDTBuilder`; the host tests run the same code.

enum FDTCPUs {
    static let maxPruned = 16

    /// Keep the CPU whose `reg` is `bootCPU` and remove the rest.
    static func pruneToBootCPU(_ builder: inout FDTBuilder, bootCPU: UInt64) -> Bool {
        var pruned = (UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0),
                      UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0),
                      UInt32(0), UInt32(0))
        var count = 0

        // The cores themselves. Deleting one moves everything after it, so
        // each pass looks the tree up again rather than holding offsets.
        while count < maxPruned {
            var victim: (reg: UInt64, phandle: UInt32, hasPhandle: Bool)? = nil
            let view = builder.view
            guard let cpus = view.node(atPath: "/cpus") else { break }
            view.forEachChild(cpus) { child in
                guard isCPU(view.name(of: child)) else { return true }
                guard let reg = view.property(child, "reg")?.cells(2, at: 0) else { return true }
                guard reg != bootCPU else { return true }
                let phandle = view.property(child, "phandle")?.u32
                victim = (reg, phandle ?? 0, phandle != nil)
                return false
            }
            guard let victim else { break }
            if victim.hasPhandle {
                withUnsafeMutableBytes(of: &pruned) { raw in
                    raw.storeBytes(of: victim.phandle, toByteOffset: count * 4, as: UInt32.self)
                }
                count += 1
            }
            guard let node = cpu(&builder, withReg: victim.reg) else { break }
            let ok = builder.deleteNode(node)
            builder.release(node)
            guard ok else { return false }
        }
        guard count > 0 else { return true }

        // Their entries in the CPU map, and the interrupt controller's idea
        // of which cores exist.
        return withUnsafeBytes(of: &pruned) { raw -> Bool in
            let list = raw.baseAddress!.assumingMemoryBound(to: UInt32.self)
            guard pruneCPUMap(&builder, list, count) else { return false }
            return pruneAffinities(&builder, list, count)
        }
    }

    // MARK: - the pieces

    private static func isCPU(_ name: UnsafeBufferPointer<UInt8>) -> Bool {
        name.count >= 4 && name[0] == UInt8(ascii: "c") && name[1] == UInt8(ascii: "p")
            && name[2] == UInt8(ascii: "u") && name[3] == UInt8(ascii: "@")
    }

    private static func contains(_ list: UnsafePointer<UInt32>, _ count: Int, _ value: UInt32) -> Bool {
        for i in 0..<count where list[i] == value { return true }
        return false
    }

    private static func cpu(_ builder: inout FDTBuilder, withReg reg: UInt64) -> FDTBuilder.NodeRef? {
        var found: FDT.Node? = nil
        let view = builder.view
        guard let cpus = view.node(atPath: "/cpus") else { return nil }
        view.forEachChild(cpus) { child in
            if isCPU(view.name(of: child)), view.property(child, "reg")?.cells(2, at: 0) == reg {
                found = child
                return false
            }
            return true
        }
        guard let found, let cpus2 = builder.node(.path(FDT.buf("/cpus"))) else { return nil }
        builder.release(cpus2)
        return builder.nodeAt(found)
    }

    /// `/cpus/cpu-map/cluster*/core*` points at CPUs by phandle. Drop the
    /// cores that lost theirs, then close the gaps: the binding numbers them
    /// from zero and a hole is not something every reader forgives.
    private static func pruneCPUMap(_ builder: inout FDTBuilder,
                                    _ pruned: UnsafePointer<UInt32>, _ count: Int) -> Bool {
        while true {
            var doomed: (cluster: Int, core: Int)? = nil
            let view = builder.view
            guard let map = view.node(atPath: "/cpus/cpu-map") else { return true }
            var clusterIndex = 0
            view.forEachChild(map) { cluster in
                var coreIndex = 0
                view.forEachChild(cluster) { core in
                    if let phandle = view.property(core, "cpu")?.u32,
                       contains(pruned, count, phandle) {
                        doomed = (clusterIndex, coreIndex)
                        return false
                    }
                    coreIndex += 1
                    return true
                }
                if doomed != nil { return false }
                clusterIndex += 1
                return true
            }
            guard let doomed else { break }
            guard let node = child(&builder, at: doomed.cluster, then: doomed.core) else { break }
            let ok = builder.deleteNode(node)
            builder.release(node)
            guard ok else { return false }
        }
        return renumber(&builder)
    }

    /// The `cluster`th child of /cpus/cpu-map, and its `core`th child.
    private static func child(_ builder: inout FDTBuilder, at cluster: Int,
                              then core: Int) -> FDTBuilder.NodeRef? {
        var found: FDT.Node? = nil
        let view = builder.view
        guard let map = view.node(atPath: "/cpus/cpu-map") else { return nil }
        var clusterIndex = 0
        view.forEachChild(map) { node in
            if clusterIndex == cluster {
                var coreIndex = 0
                view.forEachChild(node) { inner in
                    if coreIndex == core { found = inner; return false }
                    coreIndex += 1
                    return true
                }
                return false
            }
            clusterIndex += 1
            return true
        }
        guard let found else { return nil }
        return builder.nodeAt(found)
    }

    /// core0..N in each cluster, cluster0..N in the map, no empty clusters.
    private static func renumber(_ builder: inout FDTBuilder) -> Bool {
        // Empty clusters first, so the numbering that follows is final.
        while true {
            var empty: Int? = nil
            let view = builder.view
            guard let map = view.node(atPath: "/cpus/cpu-map") else { return true }
            var index = 0
            view.forEachChild(map) { cluster in
                var children = 0
                view.forEachChild(cluster) { _ in children += 1; return true }
                if children == 0 { empty = index; return false }
                index += 1
                return true
            }
            guard let empty else { break }
            guard let node = cluster(&builder, at: empty) else { break }
            let ok = builder.deleteNode(node)
            builder.release(node)
            guard ok else { return false }
        }

        var clusterCount = 0
        builder.view.node(atPath: "/cpus/cpu-map").map { map in
            builder.view.forEachChild(map) { _ in clusterCount += 1; return true }
        }
        for index in 0..<clusterCount {
            guard let node = cluster(&builder, at: index) else { return false }
            var name = NameBuffer("cluster")
            name.appendDecimal(UInt64(index))
            let renamed = name.withBuffer { builder.renameNode(node, to: $0) }
            builder.release(node)
            guard renamed else { return false }

            var coreCount = 0
            let view = builder.view
            if let c = clusterNode(view, at: index) {
                view.forEachChild(c) { _ in coreCount += 1; return true }
            }
            for core in 0..<coreCount {
                guard let node = child(&builder, at: index, then: core) else { return false }
                var name = NameBuffer("core")
                name.appendDecimal(UInt64(core))
                let renamed = name.withBuffer { builder.renameNode(node, to: $0) }
                builder.release(node)
                guard renamed else { return false }
            }
        }
        return true
    }

    private static func clusterNode(_ view: FDT, at index: Int) -> FDT.Node? {
        var found: FDT.Node? = nil
        guard let map = view.node(atPath: "/cpus/cpu-map") else { return nil }
        var i = 0
        view.forEachChild(map) { node in
            if i == index { found = node; return false }
            i += 1
            return true
        }
        return found
    }

    private static func cluster(_ builder: inout FDTBuilder, at index: Int) -> FDTBuilder.NodeRef? {
        guard let node = clusterNode(builder.view, at: index) else { return nil }
        return builder.nodeAt(node)
    }

    /// The interrupt controller lists which cores an affinity covers. A
    /// phandle in there that no longer names a node is a dangling reference.
    private static func pruneAffinities(_ builder: inout FDTBuilder,
                                        _ pruned: UnsafePointer<UInt32>, _ count: Int) -> Bool {
        var scratch = (UInt64(0), UInt64(0), UInt64(0), UInt64(0),
                       UInt64(0), UInt64(0), UInt64(0), UInt64(0))
        while true {
            var target: (node: FDT.Node, kept: Int)? = nil
            let view = builder.view
            guard let (aic, _) = view.node(compatible: "apple,aic") else { return true }
            guard let affinities = view.child(aic, named: FDT.buf("affinities")) else { return true }
            view.forEachChild(affinities) { entry in
                guard let cpus = view.property(entry, "cpus") else { return true }
                var index = 0
                var kept = 0
                var changed = false
                while let phandle = cpus.u32(at: index) {
                    if contains(pruned, count, phandle) {
                        changed = true
                    } else {
                        withUnsafeMutableBytes(of: &scratch) { raw in
                            raw.storeBytes(of: phandle.byteSwapped, toByteOffset: kept * 4, as: UInt32.self)
                        }
                        kept += 1
                    }
                    index += 1
                }
                if changed { target = (entry, kept); return false }
                return true
            }
            guard let target else { return true }
            guard let node = builder.nodeAt(target.node) else { return false }
            let ok = withUnsafeBytes(of: &scratch) { raw -> Bool in
                let bytes = UnsafeBufferPointer(start: raw.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                                count: target.kept * 4)
                return builder.setProperty(node, FDT.buf("cpus"), bytes)
            }
            builder.release(node)
            guard ok else { return false }
        }
    }
}

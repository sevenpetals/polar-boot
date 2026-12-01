// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Apple DART: the IOMMU between a device and memory. Addresses a device
// issues are IOVAs, which the DART translates through its own page tables.
//
//   IOVA  ->  DART  ->  physical address
//
// Which registers, which table shape and how the IOVA splits are all in
// `DARTLayout.swift` (`DARTKind`, `DARTTables`); this file is the part that
// reads and writes them. Layout follows m1n1's src/dart.c for t8020/t6000 and
// m1n1's proxyclient dart8110.py for t8110, which is the only one of the two
// that knows about the third table level t8120 uses.

import _Volatile

struct DART {
    typealias Kind = DARTKind

    let base: UInt
    let kind: Kind

    private func reg(_ off: UInt) -> VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: base + off) }
    private func writeReg(_ off: UInt, _ v: UInt32) { reg(off).store(v) }

    // MARK: - registers

    /// Translation control for one stream.
    func tcr(stream: Int) -> UInt32 { reg(kind.tcrOffset + UInt(stream) * 4).load() }
    func translationEnabled(stream: Int) -> Bool { tcr(stream: stream) & kind.translateEnableBit != 0 }
    func bypassed(stream: Int) -> Bool { tcr(stream: stream) & kind.bypassBit != 0 }
    /// t8110 only: is the third table level in front of the usual two? Read
    /// from the stream's TCR, never inferred from the device tree.
    func fourLevels(stream: Int) -> Bool {
        kind.fourLevelsBit != 0 && tcr(stream: stream) & kind.fourLevelsBit != 0
    }

    private func ttbrOffset(stream: Int, index: Int) -> UInt {
        kind.ttbrOffset + UInt(kind.ttbrCount * stream + index) * 4
    }
    func ttbr(stream: Int, index: Int) -> UInt32 { reg(ttbrOffset(stream: stream, index: index)).load() }

    /// The table a TTBR points at, if the entry is valid. On t8020 that is a
    /// level-1 table; on a four-level t8110 stream it is the top table.
    func tableRoot(stream: Int, index: Int) -> PhysicalAddress? {
        kind.ttbrTable(ttbr(stream: stream, index: index)).map { PhysicalAddress($0) }
    }

    /// The first 32 streams' enable bits.
    var enabledStreams: UInt32 { kind.redesigned ? reg(DARTKind.enableStreamsOffset(0)).load() : reg(0xfc).load() }
    func streamEnabled(_ stream: Int) -> Bool {
        if kind.redesigned {
            return reg(DARTKind.enableStreamsOffset(stream)).load() & (1 << UInt32(stream & 31)) != 0
        }
        return enabledStreams & (1 << UInt32(stream & 31)) != 0
    }
    /// The firmware has locked TCR and TTBR: programming them is refused.
    var configLocked: Bool { reg(kind.lockOffset).load() & kind.lockBit != 0 }

    /// Error status: the flag, the stream, the cause bits and the address.
    var error: (raw: UInt32, address: UInt64) {
        let raw = reg(kind.errorOffset).load()
        let addr = UInt64(reg(kind.errorAddressHigh).load()) << 32 | UInt64(reg(kind.errorAddressLow).load())
        return (raw, addr)
    }

    // MARK: - programming

    var leafFlags: UInt64 { kind.leafFlags }

    /// Errors latch until acknowledged, so clear one before an experiment
    /// or you will read a fault that happened long ago.
    func clearError() {
        let r = reg(kind.errorOffset)
        r.store(r.load())
    }

    /// Invalidate a stream's translations after touching its tables.
    func invalidate(stream: Int) {
        CPU.dsb()
        let deadline = Timer.now &+ Timer.ticks(milliseconds: 100)
        if kind == .gen3 {
            // gen3 moves TLB invalidation to a per-stream aperture at 0x700;
            // write the stream's slot and wait for it to clear (best-effort until
            // the exact command/busy encoding is confirmed on the machine).
            let slot = reg(DARTKind.tlbiApertureStream(stream))
            slot.store(1)
            while slot.load() != 0 && Timer.now < deadline {}
            return
        }
        if kind == .t8110 {
            let op = reg(DARTKind.tlbOperationOffset)
            op.store(DARTKind.tlbFlushStream(stream))
            while op.load() & DARTKind.tlbBusyBit != 0 && Timer.now < deadline {}
            return
        }
        writeReg(0x34, 1 << UInt32(stream))            // STREAM_SELECT
        writeReg(0x20, 1 << 20)                        // STREAM_COMMAND: invalidate
        while reg(0x20).load() & (1 << 2) != 0 && Timer.now < deadline {}
    }

    /// t8110: a stream translates nothing until it is enabled here, whatever
    /// its TCR says. t8020 keeps the same information in one word at 0xfc.
    func enableStream(_ stream: Int) {
        if kind.redesigned {
            writeReg(DARTKind.enableStreamsOffset(stream), 1 << UInt32(stream & 31))
        } else {
            let r = reg(0xfc)
            r.store(r.load() | (1 << UInt32(stream & 31)))
        }
    }

    private func zeroedTable() -> PhysicalAddress? {
        guard let p = PageAllocator.allocate() else { return nil }
        guard let words = UnsafeMutablePointer<UInt64>(bitPattern: UInt(p.raw)) else { return nil }
        for i in 0..<DARTTables.entriesPerTable { words[i] = 0 }
        var off: UInt64 = 0
        while off < DARTTables.pageSize { CPU.Cache.cleanToPoC(p.raw + off); off += 64 }
        CPU.dsb()
        return p
    }

    /// The level-1 table for `iova` — the one indexed by IOVA[35:25] — creating
    /// the TTBR entry and, on a four-level stream, the top-table entry on the
    /// way when `create` is set. nil when it does not exist and may not be
    /// made. (A locked DART ignores the TTBR write; m1n1 writes it anyway and
    /// so does this, so the two behave the same on the machine.)
    private func level1Table(stream: Int, iova: UInt64, create: Bool) -> PhysicalAddress? {
        let index = kind.redesigned ? 0 : DARTTables.ttbrIndex(iova)
        var root = tableRoot(stream: stream, index: index)
        if root == nil {
            guard create, let fresh = zeroedTable() else { return nil }
            writeReg(ttbrOffset(stream: stream, index: index), kind.ttbrValue(for: fresh.raw))
            root = fresh
        }
        guard let rootTable = root else { return nil }
        guard kind.redesigned, fourLevels(stream: stream) else { return rootTable }
        guard let top = entries(rootTable) else { return nil }
        let i0 = DARTTables.topIndex(iova)
        if DARTKind.isValid(top[i0]) { return PhysicalAddress(kind.next(top[i0])) }
        guard create, let fresh = zeroedTable() else { return nil }
        top[i0] = kind.tableEntry(for: fresh.raw)
        Self.publish(top + i0)
        return fresh
    }

    /// Map `pages` 16 KB pages of `pa` at `iova` for one stream, building the
    /// tables (and the TTBR entry) as needed. Existing tables are reused.
    func map(stream: Int, iova: UInt64, to pa: PhysicalAddress, pages: Int = 1) -> Bool {
        var v = iova
        var phys = pa
        for _ in 0..<pages {
            guard let l1pa = level1Table(stream: stream, iova: v, create: true),
                  let l1p = entries(l1pa) else { return false }
            let i1 = DARTTables.level1Index(v)
            var l2pa = DARTKind.isValid(l1p[i1]) ? PhysicalAddress(kind.next(l1p[i1])) : nil
            if l2pa == nil {
                guard let fresh = zeroedTable() else { return false }
                l1p[i1] = kind.tableEntry(for: fresh.raw)
                Self.publish(l1p + i1)
                l2pa = fresh
            }
            guard let l2 = l2pa, let l2p = entries(l2) else { return false }
            l2p[DARTTables.level2Index(v)] = kind.leafEntry(for: phys.raw)
            Self.publish(l2p + DARTTables.level2Index(v))
            v &+= DARTTables.pageSize
            phys = phys + DARTTables.pageSize
        }
        if kind.redesigned && !streamEnabled(stream) { enableStream(stream) }
        invalidate(stream: stream)
        return true
    }

    /// Give a stream a fresh, empty table and turn translation on — m1n1's
    /// `dart_init` with `keep_pts` false. Whatever the firmware left mapped is
    /// dropped (TTBR 0 only: every IOVA a caller of this uses is below 2^36).
    /// On a locked DART the TCR and TTBR writes are refused, so the firmware's
    /// tables stay and `map` adds to them, which is what m1n1 does too.
    @discardableResult
    func takeOver(stream: Int) -> Bool {
        if !configLocked {
            guard let root = zeroedTable() else { return false }
            writeReg(ttbrOffset(stream: stream, index: 0), kind.ttbrValue(for: root.raw))
            for i in 1..<kind.ttbrCount { writeReg(ttbrOffset(stream: stream, index: i), 0) }
            writeReg(kind.tcrOffset + UInt(stream) * 4, kind.translateEnableBit)
        }
        enableStream(stream)
        invalidate(stream: stream)
        return true
    }

    /// Hand a stream back the way m1n1's `dart_shutdown` does: bypass the
    /// DART and the DAPF and forget the tables, so the next owner's driver
    /// starts from a stream nobody translates for. The table pages are not
    /// freed — this runs just before a handover, when nothing allocates again.
    func release(stream: Int) {
        guard !configLocked else { return }
        writeReg(kind.tcrOffset + UInt(stream) * 4, kind.bypassBit | kind.bypassDAPFBit)
        for i in 0..<kind.ttbrCount { writeReg(ttbrOffset(stream: stream, index: i), 0) }
        invalidate(stream: stream)
    }

    func unmap(stream: Int, iova: UInt64, pages: Int = 1) {
        var v = iova
        for _ in 0..<pages {
            if let l1 = level1Table(stream: stream, iova: v, create: false), let l1p = entries(l1) {
                let e1 = l1p[DARTTables.level1Index(v)]
                if DARTKind.isValid(e1), let l2p = entries(PhysicalAddress(kind.next(e1))) {
                    l2p[DARTTables.level2Index(v)] = 0
                }
            }
            v &+= DARTTables.pageSize
        }
        invalidate(stream: stream)
    }

    // MARK: - translation

    static let pageSize: UInt64 = DARTTables.pageSize

    /// A table entry the DART must see: it does not snoop the CPU's caches
    /// (FreeBSD apple_dart_adopt), so clean the line to PoC. A no-op cost on
    /// iBoot's tables, which are mapped non-cacheable.
    private static func publish(_ e: UnsafeMutablePointer<UInt64>) {
        CPU.Cache.cleanToPoC(UInt64(UInt(bitPattern: e)))
        CPU.dsb()
    }

    private func entries(_ pa: PhysicalAddress) -> UnsafeMutablePointer<UInt64>? {
        // A table is a page of RAM, whoever wrote the entry that names it. An
        // address outside RAM is a mis-decoded entry (a page-table walk that
        // trusted one on t8142 took a data abort) and is
        // reported, not dereferenced.
        let inRAM = pa.raw >= Platform.ramBase.raw && pa.raw - Platform.ramBase.raw < Platform.ramSize
            && Platform.ramSize - (pa.raw - Platform.ramBase.raw) >= Self.pageSize
        guard pa.raw & (Self.pageSize - 1) == 0, inRAM || DARTTableRegions.contains(pa.raw, Self.pageSize) else {
            Console.write("dart: table at "); Console.writeHex(pa.raw)
            Console.writeLine(" is not a page of RAM; entry not followed")
            return nil
        }
        // Tables live wherever the firmware put them, which is not always
        // inside the window we mapped at boot.
        guard MMU.mapIfNeeded(pa, size: Self.pageSize) else { return nil }
        return UnsafeMutablePointer<UInt64>(bitPattern: UInt(pa.raw))
    }

    private func next(_ entry: UInt64) -> PhysicalAddress { PhysicalAddress(kind.next(entry)) }
    private func isValid(_ entry: UInt64) -> Bool { DARTKind.isValid(entry) }

    /// Walk the live tables the way the hardware would.
    func translate(stream: Int, iova: UInt64) -> PhysicalAddress? {
        guard let l1 = level1Table(stream: stream, iova: iova, create: false),
              let l1p = entries(l1) else { return nil }
        let e1 = l1p[DARTTables.level1Index(iova)]
        guard isValid(e1), let l2p = entries(next(e1)) else { return nil }
        let e2 = l2p[DARTTables.level2Index(iova)]
        guard isValid(e2) else { return nil }
        return PhysicalAddress(next(e2).raw | (iova & (Self.pageSize - 1)))
    }

    /// Every level-1 table a stream has, with the value of its IOVA[.. :36]
    /// bits: the TTBR number on t8020, the top-table index on a four-level
    /// t8110 stream, 0 on a two-level one. Stops when `body` returns false.
    private func forEachLevel1Table(stream: Int, _ body: (Int, PhysicalAddress) -> Bool) {
        if kind != .t8110 {
            for t in 0..<kind.ttbrCount {
                if let l1 = tableRoot(stream: stream, index: t), !body(t, l1) { return }
            }
            return
        }
        guard let root = tableRoot(stream: stream, index: 0) else { return }
        guard fourLevels(stream: stream) else { _ = body(0, root); return }
        guard let top = entries(root) else { return }
        for i0 in 0..<DARTTables.entriesPerTable where isValid(top[i0]) {
            if !body(i0, next(top[i0])) { return }
        }
    }

    /// The other direction: which IOVA this stream sees `physical` at, found by
    /// walking every valid leaf. m1n1's `dart_search`.
    ///
    /// There is no reverse map in the hardware, so this really is a scan — but
    /// only of the tables that exist, and a DART with a framebuffer mapped has
    /// two or three valid level-1 entries, not two thousand. It is the only way
    /// to answer "where does the display controller think its framebuffer is",
    /// which is a question the device tree has to answer for a kernel that
    /// takes the screen over without reprogramming the IOMMU.
    ///
    /// (m1n1 stops its level-1 and level-2 loops one entry short of the end of
    /// each table. Nothing on these machines is mapped through the last slot,
    /// so the two agree in practice; this one scans the whole table.)
    func search(stream: Int, physical: PhysicalAddress) -> UInt64? {
        var found: UInt64? = nil
        forEachLevel1Table(stream: stream) { top, l1 in
            guard let level1 = entries(l1) else { return true }
            for i1 in 0..<DARTTables.entriesPerTable {
                let e1 = level1[i1]
                guard isValid(e1), let level2 = entries(next(e1)) else { continue }
                for i2 in 0..<DARTTables.entriesPerTable where isValid(level2[i2]) {
                    if next(level2[i2]).raw == physical.raw {
                        found = DARTTables.iova(top: top, level1: i1, level2: i2)
                        return false
                    }
                }
            }
            return true
        }
        return found
    }

    /// `search`, plus m1n1's insistence that the whole range is mapped in one
    /// piece: a carveout that is contiguous in physical memory and scattered in
    /// IOVA space cannot be described by one `iommu-addresses` entry, so it is
    /// better reported as not mapped at all.
    func contiguousMapping(stream: Int, physical: PhysicalAddress, size: UInt64) -> UInt64? {
        guard size > 0, let iova = search(stream: stream, physical: physical) else { return nil }
        guard let end = translate(stream: stream, iova: iova &+ size &- 1),
              end.raw == physical.raw &+ size &- 1 else { return nil }
        return iova
    }

    func dumpWalk(stream: Int, iova: UInt64) {
        Console.write("  IOVA "); Console.writeHex(iova)
        Console.write(" stream "); Console.writeDecimal(UInt64(stream)); Console.putByte(0x0a)
        let t = kind.redesigned ? 0 : DARTTables.ttbrIndex(iova)
        guard let root = tableRoot(stream: stream, index: t) else {
            Console.write("  TTBR"); Console.writeDecimal(UInt64(t)); Console.writeLine(" invalid")
            return
        }
        Console.write("  TTBR"); Console.writeDecimal(UInt64(t))
        Console.write(" -> "); Console.writeHex(root.raw); Console.putByte(0x0a)
        var l1 = root
        if kind.redesigned && fourLevels(stream: stream) {
            guard let top = entries(root) else { Console.writeLine("  (top table unreachable)"); return }
            let i0 = DARTTables.topIndex(iova)
            let e0 = top[i0]
            Console.write("  L0["); Console.writeDecimal(UInt64(i0)); Console.write("] = "); Console.writeHex(e0)
            if !isValid(e0) { Console.writeLine("  invalid"); return }
            Console.putByte(0x0a)
            l1 = next(e0)
        }
        guard let l1p = entries(l1) else { Console.writeLine("  (level 1 table unreachable)"); return }
        let i1 = DARTTables.level1Index(iova)
        let e1 = l1p[i1]
        Console.write("  L1["); Console.writeDecimal(UInt64(i1)); Console.write("] = "); Console.writeHex(e1)
        if !isValid(e1) { Console.writeLine("  invalid"); return }
        Console.putByte(0x0a)
        guard let l2p = entries(next(e1)) else { Console.writeLine("  (level 2 table unreachable)"); return }
        let i2 = DARTTables.level2Index(iova)
        let e2 = l2p[i2]
        Console.write("  L2["); Console.writeDecimal(UInt64(i2)); Console.write("] = "); Console.writeHex(e2)
        if !isValid(e2) { Console.writeLine("  invalid"); return }
        Console.write("  -> PA "); Console.writeHex(next(e2).raw); Console.putByte(0x0a)
    }

    /// Print the first `limit` mappings a stream has, which is how you find
    /// out what the firmware left behind.
    func dumpMappings(stream: Int, limit: Int = 16) {
        var shown = 0
        forEachLevel1Table(stream: stream) { top, l1 in
            guard let l1p = entries(l1) else { return true }
            for i1 in 0..<DARTTables.entriesPerTable {
                let e1 = l1p[i1]
                guard isValid(e1), let l2p = entries(next(e1)) else { continue }
                for i2 in 0..<DARTTables.entriesPerTable {
                    let e2 = l2p[i2]
                    guard isValid(e2) else { continue }
                    let iova = DARTTables.iova(top: top, level1: i1, level2: i2)
                    Console.write("  "); Console.writeHex(iova, digits: 12)
                    Console.write(" -> "); Console.writeHex(next(e2).raw, digits: 10)
                    Console.write("  pte "); Console.writeHex(e2); Console.putByte(0x0a)
                    shown += 1
                    if shown >= limit { Console.writeLine("  ..."); return false }
                }
            }
            return true
        }
        if shown == 0 { Console.writeLine("  no mappings") }
    }

    /// What the device tree says, without touching a single register: an
    /// unpowered block hangs the fabric when you read it, and enumeration
    /// must never do that.
    static func describeFromTree(_ adt: ADT, _ name: UnsafeBufferPointer<UInt8>, _ node: ADT.Node, _ dart: DART) {
        Console.write("  "); Console.write(name)
        var pad = 18 - name.count
        while pad > 0 { Console.putByte(UInt8(ascii: " ")); pad -= 1 }
        Console.writeHex(UInt64(dart.base), digits: 10)
        Console.write("  "); Console.write(dart.kind.name)
        if let pm = Platform.pmgr {
            switch pm.isPowered(adt, node) {
            case .some(true): Console.write("  on ")
            case .some(false): Console.write("  off")
            case nil: Console.write("  ?  ")
            }
        }
        if let sids = adt.property(node, "sids"), let v = sids.u32 {
            Console.write("  sids "); Console.writeHex(UInt64(v), digits: 4)
        }
        // A t8120 tree writes vm-base as 64 bits (2^40 does not fit 32).
        if let vm = adt.property(node, "vm-base"), let v = vm.length == 8 ? vm.u64 : vm.u32.map({ UInt64($0) }) {
            Console.write("  vm-base "); Console.writeHex(v, digits: v > 0xffff_ffff ? 12 : 8)
        }
        Console.putByte(0x0a)
    }

    /// Register-level summary. Only for a DART you believe is powered.
    func describe(name: UnsafeBufferPointer<UInt8>) {
        Console.write("  "); Console.write(name)
        var pad = 18 - name.count
        while pad > 0 { Console.putByte(UInt8(ascii: " ")); pad -= 1 }
        Console.writeHex(UInt64(base), digits: 10)
        Console.write("  "); Console.write(kind.name)
        if configLocked { Console.write("  locked") }
        Console.write("  streams")
        var any = false
        for s in 0..<kind.streamCount where translationEnabled(stream: s) {
            Console.write(" "); Console.writeDecimal(UInt64(s))
            if fourLevels(stream: s) { Console.write("(4L)") }
            any = true
        }
        if !any { Console.write(" none") }
        let e = error
        if e.raw & (1 << 31) != 0 {
            Console.write("  ERROR "); Console.writeHex(UInt64(e.raw), digits: 8)
            Console.write(" at "); Console.writeHex(e.address, digits: 10)
        }
        Console.putByte(0x0a)
    }

    /// The generation a `compatible` list names, nil for one we do not drive.
    static func kind(of compat: ADTProperty) -> Kind? {
        if compat.containsString("dart,t8020") { return .t8020 }
        if compat.containsString("dart,t6000") { return .t6000 }
        if compat.containsString("dart,t8110") { return .t8110 }
        if compat.containsString("dart,gen3") { return .gen3 }
        return nil
    }

    /// The DART an ADT node describes, resolved through arm-io.
    /// `regIndex` picks the register window: a DART with several instances
    /// (`dart-usb*` has two, named DARTLLT and DARTBLK in its `instance`
    /// property) is one node, and m1n1 drives the USB one through reg[1].
    static func from(_ adt: ADT, armIO: ADT.Node, node: ADT.Node, regIndex: Int = 0) -> DART? {
        guard let compat = adt.property(node, "compatible"), let kind = kind(of: compat),
              let (reg, _) = adt.reg(node, index: regIndex) else { return nil }
        DARTTableRegions.register(adt, node)
        return DART(base: UInt(adt.resolve(reg, through: armIO)), kind: kind)
    }

    /// Every DART the device tree knows about.
    static func forEach(_ adt: ADT, armIO armio: ADT.Node,
                        _ body: (UnsafeBufferPointer<UInt8>, ADT.Node, DART) -> Bool) {
        adt.forEachChild(armio) { child in
            guard let nameProp = adt.property(child, "name") else { return true }
            let name = nameProp.string
            guard name.count >= 5, name[0] == UInt8(ascii: "d"), name[1] == UInt8(ascii: "a"),
                  name[2] == UInt8(ascii: "r"), name[3] == UInt8(ascii: "t") else { return true }
            guard let dart = from(adt, armIO: armio, node: child) else { return true }
            return body(name, child, dart)
        }
    }

    /// The device-tree node behind a DART name, for callers that need its
    /// properties (power gates, for one).
    static func node(_ adt: ADT, armIO: ADT.Node, _ wanted: UnsafeBufferPointer<UInt8>) -> ADT.Node? {
        var found: ADT.Node? = nil
        forEach(adt, armIO: armIO) { name, node, _ in
            if FDT.equals(name, wanted) { found = node; return false }
            return true
        }
        return found
    }

    /// Look one up by the name in the device tree ("dart-usb0").
    static func named(_ adt: ADT, armIO: ADT.Node, _ wanted: UnsafeBufferPointer<UInt8>) -> DART? {
        var found: DART? = nil
        forEach(adt, armIO: armIO) { name, _, dart in
            if FDT.equals(name, wanted) { found = dart; return false }
            return true
        }
        return found
    }
}

/// Where iBoot keeps a DART's page tables when it set the DART up itself:
/// the node's `pt-region-<sid>` properties (t8152: e.g. dart-dcpext0 sid
/// 0x17 at 0x103ffcd0000..0x103ffd00000). That memory is iBoot's reserved
/// carveout, above the RAM boot_args hands us, so the RAM check alone
/// refuses the tables of every DCP/DCPEXT DART — the first `dcp dp 2` on
/// the M6 died there (2026-10-09). The ranges are mapped Normal
/// non-cacheable, as FreeBSD's apple_dart_adopt does: the DART walks them
/// without snooping, so every store must reach memory.
enum DARTTableRegions {
    nonisolated(unsafe) private static var regions: [(lo: UInt64, hi: UInt64)] = []

    static func contains(_ pa: UInt64, _ size: UInt64) -> Bool {
        for r in regions where pa >= r.lo && pa + size <= r.hi { return true }
        return false
    }

    /// Record (and map) every `pt-region-*` of a DART node. Each is two u64:
    /// start and end, or start and size when the second is the smaller.
    static func register(_ adt: ADT, _ node: ADT.Node) {
        adt.forEachProperty(node) { name, prop in
            guard name.count > 10, name[0] == UInt8(ascii: "p"), name[1] == UInt8(ascii: "t"),
                  name[2] == UInt8(ascii: "-"), name[3] == UInt8(ascii: "r"),
                  prop.length >= 16, let a = prop.u64(at: 0), let b = prop.u64(at: 1) else { return true }
            let lo = a, hi = b > a ? b : a &+ b
            guard hi > lo, hi - lo <= 0x100_0000, !contains(lo, hi - lo) else { return true }
            guard MMU.mapIfNeeded(PhysicalAddress(lo), size: hi - lo, .normalNC) else {
                Console.write("dart: could not map pt-region "); Console.writeHex(lo); Console.putByte(0x0a)
                return true
            }
            regions.append((lo, hi))
            return true
        }
    }
}

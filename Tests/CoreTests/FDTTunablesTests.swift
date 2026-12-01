// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// The USB-C PHY's tunables: Apple's blocks of `<offset, mask, value>` regrouped
/// into the windows the driver will apply them in, plus the calibration read out
/// of the fuse block.
///
/// Two things here are worth a test rather than a comment. The ADT's offsets are
/// relative to a block and the tree's are relative to the PHY, so every triple
/// gets a per-group displacement added — get the table wrong and USB3 comes up
/// writing to the wrong registers. And a failure has to leave *nothing* behind:
/// USB2 works without any of this, and not with half of it.
final class FDTTunablesTests: XCTestCase {
    /// One ATC entry: offset (24 bits) and size in bits packed into a word,
    /// then mask and value.
    private func entry(_ offset: UInt32, bits: UInt32 = 32, _ mask: UInt32,
                       _ value: UInt32) -> [UInt8] {
        func le(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (UInt32($0) * 8)) & 0xff) } }
        return le(offset | (bits << 24)) + le(mask) + le(value)
    }

    private func adt(_ mutate: (SyntheticADT) -> Void = { _ in }) -> SyntheticADT {
        let root = SyntheticADT("device-tree")
        // The fuse addresses are t8103's; setATCPHY reads the fuse block only
        // when /chosen/chip-id says t8103 (0x8103, little-endian).
        root.child("chosen").bytes("chip-id", [0x03, 0x81, 0x00, 0x00])
        let phy = root.child("arm-io").child("atc-phy0")
        phy.string("compatible", "atc-phy,t8103")
        // one entry in each of three groups that land in different properties
        phy.bytes("tunable_ATC0AXI2AF", entry(0x100, 0xffff_ffff, 0x1234))
        phy.bytes("tunable_ATC_FABRIC", entry(0x20, 0xff, 0x5))
        phy.bytes("tunable_USB_ACIOPHY_TOP", entry(0x40, 0xf0, 0x30))
        phy.bytes("tunable_AUS_CMN_SHM", entry(0x4, 0x1, 0x1))
        phy.bytes("tunable_AUS_CMN_TOP", entry(0x8, 0x2, 0x2))
        phy.bytes("tunable_AUSPLL_CORE", entry(0xc, 0x4, 0x4))
        phy.bytes("tunable_AUSPLL_TOP", entry(0x10, 0x8, 0x8))
        phy.bytes("tunable_CIO3PLL_CORE", entry(0x14, 0x10, 0x10))
        phy.bytes("tunable_CIO3PLL_TOP", entry(0x18, 0x20, 0x20))
        phy.bytes("tunable_DP_LN0_AUSPMA_TX_TOP", entry(0x200, 0xff00, 0x1100))
        phy.bytes("tunable_DP_LN1_AUSPMA_TX_TOP", entry(0x204, 0xff00, 0x2200))
        for name in ["tunable_USB_LN0_AUSPMA_TX_TOP", "tunable_USB_LN0_AUSPMA_RX_TOP",
                     "tunable_USB_LN0_AUSPMA_RX_SHM", "tunable_USB_LN0_AUSPMA_RX_EQ",
                     "tunable_USB_LN1_AUSPMA_TX_TOP", "tunable_USB_LN1_AUSPMA_RX_TOP",
                     "tunable_USB_LN1_AUSPMA_RX_SHM", "tunable_USB_LN1_AUSPMA_RX_EQ",
                     "tunable_CIO_LN0_AUSPMA_TX_TOP", "tunable_CIO_LN0_AUSPMA_RX_TOP",
                     "tunable_CIO_LN0_AUSPMA_RX_SHM", "tunable_CIO_LN0_AUSPMA_RX_EQ",
                     "tunable_CIO_LN1_AUSPMA_TX_TOP", "tunable_CIO_LN1_AUSPMA_RX_TOP",
                     "tunable_CIO_LN1_AUSPMA_RX_SHM", "tunable_CIO_LN1_AUSPMA_RX_EQ"] {
            phy.bytes(name, entry(0x8, 0xff, 0x7))
        }
        mutate(phy)
        return root
    }

    private func tree() -> [UInt8] {
        TreeFixtures.edit(TreeFixtures.emptyTree()) { b in
            let root = b.root
            let aliases = b.addSubnode(root, named: FDT.buf("aliases"))!
            XCTAssertTrue(b.setString(aliases, FDT.buf("atcphy0"), "/soc/phy@383000000"))
            b.release(aliases)
            let soc = b.addSubnode(root, named: FDT.buf("soc"))!
            let phy = b.addSubnode(soc, named: FDT.buf("phy@383000000"))!
            b.release(phy)
            b.releaseAll()
        }
    }

    /// An environment that can answer register reads, the way the machine can.
    private struct Fuses: MachineEnvironment {
        let words: [UInt64: UInt32]
        func iommuAddress(iommu: UInt64, stream: Int, paddr: UInt64, size: UInt64) -> UInt64? { nil }
        func register32(at address: UInt64) -> UInt32? { words[address] }
        func bytes(at address: UInt64, count: Int) -> UnsafeBufferPointer<UInt8>? { nil }
        func writableMemory(at address: UInt64, count: Int) -> UnsafeMutableRawPointer? { nil }
        func powerOn(_ device: StaticString) -> Bool { false }
        func note(_ message: StaticString) {}
        func warn(_ message: StaticString) {}
    }

    private func prepared<E: MachineEnvironment>(_ adt: SyntheticADT, _ environment: E) -> [UInt8] {
        TreeFixtures.edit(tree()) { b in
            adt.withADT { XCTAssertTrue(FDTTunables.setATCPHY(&b, adt: $0, environment: environment)) }
        }
    }

    private func cells(_ tree: [UInt8], _ name: StaticString) -> [UInt32] {
        TreeFixtures.withTree(tree) { fdt in
            guard let node = fdt.node(atPath: "/soc/phy@383000000"),
                  let p = fdt.property(node, name) else { return [] }
            var out: [UInt32] = []
            var i = 0
            while let v = p.u32(at: i) { out.append(v); i += 1 }
            return out
        }
    }

    private func has(_ tree: [UInt8], _ name: StaticString) -> Bool {
        TreeFixtures.withTree(tree) { fdt in
            fdt.property(fdt.node(atPath: "/soc/phy@383000000")!, name) != nil
        }
    }

    // MARK: - the groups

    func testEachTripleIsDisplacedIntoThePHYsOwnWindow() {
        let out = prepared(adt(), NoEnvironment())
        // ATC0AXI2AF sits at 0 in the PHY, so this one is unmoved
        XCTAssertEqual(cells(out, "apple,tunable-axi2af"), [0x100, 0xffff_ffff, 0x1234])
        // DP lane 0 lives at 0xc000, lane 1 at 0x13000
        XCTAssertEqual(cells(out, "apple,tunable-lane0-dp"), [0xc200, 0xff00, 0x1100])
        XCTAssertEqual(cells(out, "apple,tunable-lane1-dp"), [0x13204, 0xff00, 0x2200])
    }

    /// Nine of Apple's lists become one property, in the table's order, and the
    /// order *is* the property.
    func testTheCommonGroupIsConcatenatedInTableOrder() {
        let out = prepared(adt(), NoEnvironment())
        XCTAssertEqual(cells(out, "apple,tunable-common-b"),
                       [0x45020, 0xff, 0x5,        // ATC_FABRIC  @0x45000
                        0x40, 0xf0, 0x30,          // USB_ACIOPHY_TOP @0
                        0xa04, 0x1, 0x1,           // AUS_CMN_SHM @0xa00
                        0x808, 0x2, 0x2,           // AUS_CMN_TOP @0x800
                        0x220c, 0x4, 0x4,          // AUSPLL_CORE @0x2200
                        0x2010, 0x8, 0x8,          // AUSPLL_TOP  @0x2000
                        0x2a14, 0x10, 0x10,        // CIO3PLL_CORE @0x2a00
                        0x2818, 0x20, 0x20])       // CIO3PLL_TOP  @0x2800
    }

    /// The old name for the same list, which downstream drivers still read.
    func testCommonIsACopyOfCommonB() {
        let out = prepared(adt(), NoEnvironment())
        XCTAssertEqual(cells(out, "apple,tunable-common"), cells(out, "apple,tunable-common-b"))
        XCTAssertFalse(cells(out, "apple,tunable-common").isEmpty)
    }

    func testALaneGroupGathersItsFourLists() {
        let out = prepared(adt(), NoEnvironment())
        // TX_TOP @0xc000, RX_TOP @0x9000, RX_SHM @0xb000, RX_EQ @0xa000
        XCTAssertEqual(cells(out, "apple,tunable-lane0-usb"),
                       [0xc008, 0xff, 0x7, 0x9008, 0xff, 0x7, 0xb008, 0xff, 0x7, 0xa008, 0xff, 0x7])
    }

    // MARK: - the refusals

    func testAMissingRequiredListLeavesNothingBehind() {
        let out = prepared(adt { $0.remove("tunable_AUSPLL_TOP") }, NoEnvironment())
        XCTAssertFalse(has(out, "apple,tunable-axi2af"),
                       "a required list missing means the whole set goes, not a partial one")
        XCTAssertFalse(has(out, "apple,tunable-common-b"))
        XCTAssertFalse(has(out, "apple,tunable-lane0-usb"))
    }

    /// The one list m1n1 marks optional, because some machines have it and
    /// some do not.
    func testTheOptionalListIsAllowedToBeAbsent() {
        let out = prepared(adt { $0.remove("tunable_CIO_CIO3PLL_TOP") }, NoEnvironment())
        XCTAssertFalse(cells(out, "apple,tunable-common-b").isEmpty)
    }

    func testATunableOutsideItsBlockIsRefused() {
        // AUS_CMN_SHM's window is 0x4000 wide; 0x4000 is one past the end.
        let out = prepared(adt { $0.bytes("tunable_AUS_CMN_SHM", self.entry(0x4000, 0x1, 0x1)) },
                           NoEnvironment())
        XCTAssertFalse(has(out, "apple,tunable-common-b"))
        XCTAssertFalse(has(out, "apple,tunable-axi2af"))
    }

    func testAnUnalignedOrOddSizedTunableIsRefused() {
        let unaligned = prepared(adt { $0.bytes("tunable_AUS_CMN_TOP", self.entry(0x6, 0x1, 0x1)) },
                                 NoEnvironment())
        XCTAssertFalse(has(unaligned, "apple,tunable-common-b"))
        let narrow = prepared(adt { $0.bytes("tunable_AUS_CMN_TOP", self.entry(0x8, bits: 16, 0x1, 0x1)) },
                              NoEnvironment())
        XCTAssertFalse(has(narrow, "apple,tunable-common-b"))
    }

    // MARK: - the calibration

    /// The fuse block is read as two 32-bit words, treated as one 64-bit value,
    /// shifted down to the field and placed into the register's mask.
    func testTheCalibrationIsReadOutOfTheFuseBlock() {
        // t8103 port 0's first fuse: bits 9..14 of 0x23d2bc434, into bits 6:0.
        let environment = Fuses(words: [0x2_3d2b_c430: 0x0000_0000,
                                        0x2_3d2b_c434: 0b111111 << 9,
                                        0x2_3d2b_c438: 0, 0x2_3d2b_c43c: 0])
        let out = prepared(adt(), environment)
        let common = cells(out, "apple,tunable-common-a")
        XCTAssertEqual(common.count, 30, "ten fuses, three cells each")
        XCTAssertEqual(Array(common[0...2]), [0x2a38, 0x7f, 0x3f])
        // the second reads bits 15..20 of the same word, which our pattern
        // leaves as 0b111111 >> 6 == 0
        XCTAssertEqual(Array(common[3...5]), [0x2a38, 0xfe_0000, 0x0])
    }

    func testAFieldIsPlacedWhereItsMaskSaysItGoes() {
        XCTAssertEqual(Tunables.place(0b101, in: 0xfe_0000), 0x0a_0000)
        XCTAssertEqual(Tunables.place(0x3, in: 0x7f), 0x3)
        XCTAssertEqual(Tunables.place(0x1f, in: 0x7c), 0x7c)
        XCTAssertEqual(Tunables.place(0x7, in: 0), 0)
    }

    /// No readable fuse block — the host, or a SoC m1n1 has no table for —
    /// means no calibration and the rest still written. m1n1 warns and goes on.
    func testAnUnreadableFuseBlockStillLeavesTheTunables() {
        let out = prepared(adt(), NoEnvironment())
        XCTAssertFalse(has(out, "apple,tunable-common-a"))
        XCTAssertFalse(cells(out, "apple,tunable-common-b").isEmpty)
    }

    /// The fuse addresses are t8103's, absolute. On any other SoC they point at
    /// a block that need not answer — on t8152 the read is a synchronous
    /// external abort that halts the machine. So a non-t8103
    /// chip-id must not touch the fuse block at all, only skip the calibration.
    final class TrapIfAsked: MachineEnvironment {
        var asked = false
        func iommuAddress(iommu: UInt64, stream: Int, paddr: UInt64, size: UInt64) -> UInt64? { nil }
        func register32(at address: UInt64) -> UInt32? { asked = true; return nil }
        func bytes(at address: UInt64, count: Int) -> UnsafeBufferPointer<UInt8>? { nil }
        func writableMemory(at address: UInt64, count: Int) -> UnsafeMutableRawPointer? { nil }
        func powerOn(_ device: StaticString) -> Bool { false }
        func note(_ message: StaticString) {}
        func warn(_ message: StaticString) {}
    }

    func testANonT8103SoCNeverReadsTheFuseBlock() {
        let env = TrapIfAsked()
        // t8152's chip-id in /chosen, everything else as t8103's tree.
        let tree = adt()
        tree.child("chosen").bytes("chip-id", [0x52, 0x81, 0x00, 0x00])   // 0x8152
        let out = prepared(tree, env)
        XCTAssertFalse(env.asked, "the fuse block must not be read on a non-t8103 SoC")
        XCTAssertFalse(has(out, "apple,tunable-common-a"), "no fuse calibration off-t8103")
        XCTAssertFalse(cells(out, "apple,tunable-common-b").isEmpty, "the rest is still written")
    }

    // MARK: - the decoders

    func testTheATCEncodingUnpacksOffsetAndSize() {
        var raw = entry(0x1234, bits: 32, 0xf0, 0x50) + entry(0x2000, bits: 16, 0xff, 0x11)
        raw.withUnsafeBufferPointer { bytes in
            let p = ADTProperty(data: UnsafeRawPointer(bytes.baseAddress!), length: bytes.count)
            var seen: [(UInt64, UInt64, UInt64, Int)] = []
            Tunables.forEachATC(p) { seen.append(($0.offset, $0.mask, $0.value, $0.sizeBytes)); return true }
            XCTAssertEqual(seen.count, 2)
            XCTAssertEqual(seen[0].0, 0x1234)
            XCTAssertEqual(seen[0].3, 4)
            XCTAssertEqual(seen[1].0, 0x2000)
            XCTAssertEqual(seen[1].3, 2, "16 bits is two bytes")
        }
    }

    /// The other encoding, which the coprocessors' tunables use and which
    /// nothing on the host could reach before this was split out.
    func testTheWideEncodingReadsSixtyFourBitMasks() {
        func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (UInt32($0) * 8)) & 0xff) } }
        func le64(_ v: UInt64) -> [UInt8] { (0..<8).map { UInt8((v >> (UInt64($0) * 8)) & 0xff) } }
        var raw = le32(0x40) + le32(4) + le64(0xffff_ffff) + le64(0xdead_beef)
        raw += le32(0x48) + le32(8) + le64(0xffff_ffff_ffff_ffff) + le64(0x1234_5678_9abc_def0)
        raw.withUnsafeBufferPointer { bytes in
            let p = ADTProperty(data: UnsafeRawPointer(bytes.baseAddress!), length: bytes.count)
            var seen: [Tunables.Entry] = []
            Tunables.forEachWide(p) { seen.append($0); return true }
            XCTAssertEqual(seen.count, 2)
            XCTAssertEqual(seen[0].offset, 0x40)
            XCTAssertEqual(seen[0].sizeBytes, 4)
            XCTAssertEqual(seen[0].value, 0xdead_beef)
            XCTAssertEqual(seen[1].sizeBytes, 8)
            XCTAssertEqual(seen[1].value, 0x1234_5678_9abc_def0)
            XCTAssertEqual(seen[1].mask, 0xffff_ffff_ffff_ffff)
        }
    }
}

// MARK: - the two-group calibration

extension FDTTunablesTests {

    private func fuses(port: Int) -> [(address: UInt64, bit: UInt32, length: UInt32,
                                       offset: UInt64, mask: UInt32,
                                       group: FDTTunables.FuseGroup)] {
        var out: [(UInt64, UInt32, UInt32, UInt64, UInt32, FDTTunables.FuseGroup)] = []
        FDTTunables.forEachFuse(port: port) { a, b, l, o, m, g in
            out.append((a, b, l, o, m, g)); return true
        }
        return out.map { (address: $0.0, bit: $0.1, length: $0.2,
                          offset: $0.3, mask: $0.4, group: $0.5) }
    }

    /// The defect this exists for: on port 1 the same field is fused twice at
    /// the same address and bit, read **five** bits wide for CIO3PLL and
    /// **four** for AUSPLL. Flattened, the narrower read comes last and wins.
    func testPort1FusesTheSameTrimFieldAtTwoWidths() {
        let trim = fuses(port: 1).filter { $0.offset == FDTTunables.ausCommonShimBlkVreg }
        XCTAssertEqual(trim.count, 2)
        XCTAssertEqual(trim[0].address, trim[1].address)
        XCTAssertEqual(trim[0].bit, trim[1].bit)
        XCTAssertEqual(trim[0].length, 5)
        XCTAssertEqual(trim[0].group, .cio)
        XCTAssertEqual(trim[1].length, 4)
        XCTAssertEqual(trim[1].group, .auspll)
    }

    /// What the width costs, in the value that reaches the register.
    /// `AUS_VREG_TRIM` is `GENMASK(6, 2)`; the four-bit read drops bit 6.
    func testTheNarrowReadLosesTheTopBitOfTheTrim() {
        let trim = fuses(port: 1).filter { $0.offset == FDTTunables.ausCommonShimBlkVreg }
        let fused: UInt64 = 0b10000            // only the bit the short read drops
        func value(_ e: (length: UInt32, mask: UInt32)) -> UInt32 {
            Tunables.place(fused & ((UInt64(1) << UInt64(e.length)) - 1), in: e.mask)
        }
        XCTAssertEqual(value((trim[0].length, trim[0].mask)), 0x40, "CIO3PLL, five bits")
        XCTAssertEqual(value((trim[1].length, trim[1].mask)), 0x00, "AUSPLL, four bits")
    }

    /// Port 0 fuses it the same width twice, which is why only port 1 is bitten.
    func testPort0IsUnaffected() {
        let trim = fuses(port: 0).filter { $0.offset == FDTTunables.ausCommonShimBlkVreg }
        XCTAssertEqual(trim.count, 2)
        XCTAssertEqual(trim[0].length, trim[1].length)
    }

    /// Every entry belongs to exactly one group, and the groups are contiguous:
    /// CIO first, AUSPLL after. A consumer that concatenates them gets the flat
    /// list back, which is what keeps the original property meaningful.
    func testTheGroupsAreContiguousAndPartitionTheTable() {
        for port in 0...1 {
            let all = fuses(port: port)
            XCTAssertFalse(all.isEmpty, "port \(port)")
            let firstAus = all.firstIndex { $0.group == .auspll }
            XCTAssertNotNil(firstAus, "port \(port) has an AUSPLL group")
            for (i, e) in all.enumerated() {
                XCTAssertEqual(e.group, i < firstAus! ? .cio : .auspll,
                               "port \(port) entry \(i) is out of its group")
            }
        }
    }

    /// The tree keeps the flat property and gains one per group; the two new
    /// ones concatenated are the old one, so nothing is invented or dropped.
    func testTheSplitPropertiesPartitionTheFlatOne() {
        let environment = Fuses(words: [0x2_3d2b_c430: 0xffff_ffff,
                                        0x2_3d2b_c434: 0xffff_ffff,
                                        0x2_3d2b_c438: 0xffff_ffff,
                                        0x2_3d2b_c43c: 0xffff_ffff])
        let out = prepared(adt(), environment)
        let flat = cells(out, "apple,tunable-common-a")
        let cio = cells(out, "apple,tunable-common-a-cio")
        let aus = cells(out, "apple,tunable-common-a-auspll")
        XCTAssertFalse(cio.isEmpty)
        XCTAssertFalse(aus.isEmpty)
        XCTAssertEqual(cio + aus, flat)
        XCTAssertEqual(flat.count % 3, 0)
    }

    /// An unreadable fuse block leaves none of the three behind, not one of them.
    func testAnUnreadableFuseBlockLeavesNoSplitPropertiesEither() {
        let out = prepared(adt(), NoEnvironment())
        XCTAssertFalse(has(out, "apple,tunable-common-a"))
        XCTAssertFalse(has(out, "apple,tunable-common-a-cio"))
        XCTAssertFalse(has(out, "apple,tunable-common-a-auspll"))
    }
}

// MARK: - the cleanup table is the only thing holding integrity

extension FDTTunablesTests {

    /// Every `apple,tunable-*` property the phy node ends up with.
    private func tunableNames(_ tree: [UInt8]) -> Set<String> {
        TreeFixtures.withTree(tree) { fdt -> Set<String> in
            guard let node = fdt.node(atPath: "/soc/phy@383000000") else { return [] }
            var out: Set<String> = []
            fdt.forEachProperty(node) { name, _ in
                let s = String(decoding: name, as: UTF8.self)
                if s.hasPrefix("apple,tunable-") { out.insert(s) }
                return true
            }
            return out
        }
    }

    private var registeredNames: Set<String> {
        var out: Set<String> = []
        FDTTunables.forEachPropertyName { name in
            name.withUTF8Buffer { buffer in
                _ = out.insert(String(decoding: buffer, as: UTF8.self))
            }
        }
        return out
    }

    /// **The guard on the only thing that makes a failure clean.**
    ///
    /// `copy` does no inline cleanup: when it gives up half way it walks
    /// `forEachPropertyName` and deletes, so "leave nothing half-written" is
    /// true exactly as long as that hand-written table lists everything that
    /// can be written. Nothing enforces that — #41 added two properties and
    /// remembered to register them, and had it not, a port that failed after
    /// they were written would keep them as orphans while the comment claimed
    /// otherwise.
    ///
    /// Subset, not equality: some entries are written only when the ADT has
    /// the matching list, so a name can be registered and legitimately absent.
    /// The direction that matters is that nothing is *emitted* unregistered.
    func testEveryPropertyWrittenIsOneTheCleanupKnowsAbout() {
        let environment = Fuses(words: [0x2_3d2b_c430: 0xffff_ffff,
                                        0x2_3d2b_c434: 0xffff_ffff,
                                        0x2_3d2b_c438: 0xffff_ffff,
                                        0x2_3d2b_c43c: 0xffff_ffff])
        let written = tunableNames(prepared(adt(), environment))
        XCTAssertFalse(written.isEmpty, "the fixture should write some tunables")
        let unregistered = written.subtracting(registeredNames)
        XCTAssertTrue(unregistered.isEmpty,
                      "written but not in forEachPropertyName, so a failed port "
                      + "would leave them behind: \(unregistered.sorted())")
    }

    /// The same, with no fuse block: the calibration properties are the ones
    /// #41 added, and they have their own delete path.
    func testTheFuselessPathAlsoWritesOnlyRegisteredNames() {
        let written = tunableNames(prepared(adt(), NoEnvironment()))
        XCTAssertTrue(written.subtracting(registeredNames).isEmpty,
                      "\(written.subtracting(registeredNames).sorted())")
    }

    /// These errors only ever show on the failure path — a port whose ADT is
    /// short a required list — so this walks it directly rather than trusting
    /// that the happy path implies it.
    func testAFailedPortIsLeftWithNoTunablesAtAll() {
        // `adt`'s closure is handed the phy node itself, not the root.
        let tree = adt { phy in
            // Drop a required list: `copy` must give up and delete everything.
            phy.remove("tunable_ATC0AXI2AF")
        }
        let environment = Fuses(words: [0x2_3d2b_c430: 0xffff_ffff,
                                        0x2_3d2b_c434: 0xffff_ffff,
                                        0x2_3d2b_c438: 0xffff_ffff,
                                        0x2_3d2b_c43c: 0xffff_ffff])
        let written = tunableNames(prepared(tree, environment))
        XCTAssertTrue(written.isEmpty, "left behind: \(written.sorted())")
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// The fixups that copy Apple's own words into the tree: which firmware the
/// machine last booted, who the machine is, what keyboard is under the lid.
/// The real ADT is not in the repository, so these run against `SyntheticADT`
/// — and `ConformanceTests` checks the same code against m1n1's own output
/// where the fixture set exists.
final class FDTIdentityTests: XCTestCase {
    /// / { chassis-type = "laptop"; chosen { }; }
    private func makeDTB() -> [UInt8] {
        var s: [UInt8] = []
        func be32(_ v: UInt32) { s += [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
        func name(_ n: String) { s += Array(n.utf8) + [0]; while s.count % 4 != 0 { s.append(0) } }
        let strings = Array("chassis-type\0".utf8)
        be32(1); name("")
        be32(3); be32(7); be32(0); s += Array("laptop\0".utf8); s.append(0)
        be32(1); name("chosen")
        be32(2)
        be32(2)
        be32(9)
        let structBlock = s
        s = []
        let rsv = [UInt8](repeating: 0, count: 16)
        let structOff = 40 + rsv.count, stringsOff = structOff + structBlock.count
        be32(0xd00dfeed); be32(UInt32(stringsOff + strings.count)); be32(UInt32(structOff))
        be32(UInt32(stringsOff)); be32(40); be32(17); be32(16); be32(0)
        be32(UInt32(strings.count)); be32(UInt32(structBlock.count))
        return s + rsv + structBlock + strings
    }

    private func prepared(_ adt: SyntheticADT, mix: UInt64 = 0) -> [UInt8] {
        let source = makeDTB()
        let capacity = source.count + 8192
        var out = [UInt8](repeating: 0, count: capacity)
        var written = 0
        source.withUnsafeBufferPointer { src in
            let fdt = FDT(at: UInt64(UInt(bitPattern: src.baseAddress!)))!
            out.withUnsafeMutableBytes { raw in
                var b = FDTBuilder.open(fdt, into: raw.baseAddress!, capacity: capacity)!
                adt.withADT { adt in
                    XCTAssertTrue(FDTChosen.setFirmwareVersions(&b, adt: adt))
                    XCTAssertTrue(FDTChosen.setSeeds(&b, adt: adt, mix: mix))
                    XCTAssertTrue(FDTIdentity.setSerialNumber(&b, adt: adt))
                    XCTAssertTrue(FDTIdentity.setSMBIOS(&b, adt: adt))
                    XCTAssertTrue(FDTChosen.setKeyboardLayout(&b, adt: adt))
                }
                XCTAssertNil(b.view.validate(), "the tree did not survive the identity fixups")
                written = b.finish()
            }
        }
        return Array(out[0..<written])
    }

    private func string(_ tree: [UInt8], _ path: StaticString, _ property: StaticString) -> String? {
        tree.withUnsafeBufferPointer { bytes in
            let fdt = FDT(at: UInt64(UInt(bitPattern: bytes.baseAddress!)))!
            guard let node = fdt.node(atPath: path),
                  let p = fdt.property(node, property) else { return nil }
            return String(decoding: p.string, as: UTF8.self)
        }
    }

    private func property(_ tree: [UInt8], _ path: StaticString,
                          _ property: StaticString) -> FDTProperty? {
        tree.withUnsafeBufferPointer { bytes in
            let fdt = FDT(at: UInt64(UInt(bitPattern: bytes.baseAddress!)))!
            guard let node = fdt.node(atPath: path) else { return nil }
            return fdt.property(node, property)
        }
    }

    func testTheFirmwareVersionsComeFromTheADTAndTheTable() {
        let tree = prepared(SyntheticADT.macBookAir())
        // verbatim from the ADT, and the fixed-width padding does not come with it
        XCTAssertEqual(string(tree, "/chosen", "asahi,iboot2-version"), "iBoot-8422.141.2")
        XCTAssertEqual(string(tree, "/chosen", "asahi,iboot1-version"), "iBoot-13822.41.1")
        // and the human-readable half, which only the table knows
        XCTAssertEqual(string(tree, "/chosen", "asahi,os-fw-version"), "13.5")
        XCTAssertEqual(string(tree, "/chosen", "asahi,system-fw-version"), "26.1")
        XCTAssertEqual(property(tree, "/chosen", "asahi,iboot2-version")?.length, 17)
    }

    func testANonMacKeepsItsSystemFirmwareToItself() {
        // m1n1 only reports the two firmwares separately on Macs.
        let adt = SyntheticADT("device-tree")
        adt.string("model", "iPad13,1")
        let chosen = adt.child("chosen")
        chosen.string("firmware-version", "iBoot-8422.141.2", padTo: 256)
        chosen.string("system-firmware-version", "iBoot-13822.41.1")
        let tree = prepared(adt)
        XCTAssertNil(property(tree, "/chosen", "asahi,iboot1-version"))
        XCTAssertEqual(string(tree, "/chosen", "asahi,iboot2-version"), "iBoot-8422.141.2")
    }

    func testAFirmwareTheTableHasNeverHeardOfIsNotAnError() {
        let adt = SyntheticADT("device-tree")
        adt.string("model", "MacBookPro99,1")
        adt.child("chosen").string("firmware-version", "iBoot-99999.1.1")
        let tree = prepared(adt)
        XCTAssertEqual(string(tree, "/chosen", "asahi,iboot2-version"), "iBoot-99999.1.1")
        XCTAssertEqual(string(tree, "/chosen", "asahi,os-fw-version"), "unknown")
    }

    func testTheSeedsAreCarriedAcrossAndTheKASLROneIsStirred() {
        let tree = prepared(SyntheticADT.macBookAir(), mix: 0xffff_0000_1000_0000)
        XCTAssertEqual(property(tree, "/chosen", "rng-seed")?.length, 64)
        XCTAssertEqual(property(tree, "/chosen", "rng-seed")?.bytes.first, 1)
        // the first eight bytes of the seed, little-endian, xor the mix
        let seed: UInt64 = 0x0807_0605_0403_0201
        XCTAssertEqual(property(tree, "/chosen", "kaslr-seed")?.cells(2, at: 0),
                       seed ^ 0xffff_0000_1000_0000)
    }

    func testNoRandomSeedMeansNoSeedProperties() {
        let adt = SyntheticADT("device-tree")
        adt.child("chosen")
        let tree = prepared(adt)
        XCTAssertNil(property(tree, "/chosen", "rng-seed"))
        XCTAssertNil(property(tree, "/chosen", "kaslr-seed"))
    }

    func testTheStageTwoVersionIsOurs() {
        let tree = prepared(SyntheticADT.macBookAir())
        XCTAssertEqual(string(tree, "/chosen", "asahi,m1n1-stage2-version"),
                       String(decoding: FDT.buf(Build.version), as: UTF8.self))
    }

    func testSMBIOSIsTheShapeUBootLooksFor() {
        let tree = prepared(SyntheticADT.macBookAir())
        XCTAssertEqual(string(tree, "/", "serial-number"), "C02TEST00001")
        XCTAssertEqual(string(tree, "/smbios", "compatible"), "u-boot,sysinfo-smbios")
        XCTAssertEqual(string(tree, "/smbios/smbios/system", "manufacturer"), "Apple Inc.")
        XCTAssertEqual(string(tree, "/smbios/smbios/system", "product"), "MacBookAir10,1")
        XCTAssertEqual(string(tree, "/smbios/smbios/system", "serial"), "C02TEST00001")
        XCTAssertEqual(string(tree, "/smbios/smbios/baseboard", "product"), "J313")
        XCTAssertEqual(string(tree, "/smbios/smbios/chassis", "manufacturer"), "Apple Inc.")
        // "laptop" in the tree we were handed, 0x09 in SMBIOS's numbering
        XCTAssertEqual(property(tree, "/smbios/smbios/chassis", "chassis-type")?.u32, 0x09)
    }

    func testAnADTWithoutTheIdentityPropertiesLeavesSMBIOSOut() {
        let adt = SyntheticADT("device-tree")
        adt.string("model", "MacBookAir10,1")
        let tree = prepared(adt)
        XCTAssertNil(property(tree, "/smbios", "compatible"))
        XCTAssertNil(property(tree, "/", "serial-number"))
    }

    func testTheKeyboardCodeIsTheSecondCalibrationByte() {
        let tree = prepared(SyntheticADT.macBookAir())
        XCTAssertEqual(property(tree, "/chosen", "asahi,kblang-code")?.u32, 5)
    }

    func testTheOtherKeyboardPlaceIsLookedInToo() {
        let adt = SyntheticADT("device-tree")
        adt.string("model", "MacBookPro18,3")
        adt.child("chosen")
        adt.child("arm-io").child("dockchannel-mtp").child("mtp-transport").child("keyboard")
            .bytes("kblang-calibration", [0x01, 0x0d])
        let tree = prepared(adt)
        XCTAssertEqual(property(tree, "/chosen", "asahi,kblang-code")?.u32, 0x0d)
    }

    func testTheVersionTableTakesTheFirstOfTwoBuildsThatShareAString() {
        // iBoot-8419.0.42.111.3 is listed for both 13.0 beta and 14.0 beta;
        // m1n1 stops at the first, and so must we.
        let found = FirmwareVersion.detect(FDT.buf("iBoot-8419.0.42.111.3"))
        XCTAssertEqual(String(decoding: found.version, as: UTF8.self), "13.0 beta")
    }

    func testTheVersionTableKnowsBothEnds() {
        XCTAssertEqual(String(decoding: FirmwareVersion.detect(FDT.buf("iBoot-6603.110.6.3")).version,
                              as: UTF8.self), "11.0 beta")
        XCTAssertEqual(String(decoding: FirmwareVersion.detect(FDT.buf("mBoot-18000.101.7")).version,
                              as: UTF8.self), "26.4")
        XCTAssertEqual(String(decoding: FirmwareVersion.detect(FDT.buf("iBoot-13822.41.1")).version,
                              as: UTF8.self), "26.1")
        // a prefix of a real build is not that build
        XCTAssertEqual(String(decoding: FirmwareVersion.detect(FDT.buf("iBoot-138")).version,
                              as: UTF8.self), "unknown")
    }

    // MARK: - the nvram partition

    /// A tree with a `nvram` alias pointing at a disabled placeholder, which
    /// is how the carried tree spells it.
    private func treeWithNVRAM() -> [UInt8] {
        TreeFixtures.edit(TreeFixtures.emptyTree()) { b in
            let root = b.root
            let aliases = b.addSubnode(root, named: FDT.buf("aliases"))!
            XCTAssertTrue(b.setString(aliases, FDT.buf("nvram"),
                                      "/soc/spi/flash/partitions/partition@700000"))
            b.release(aliases)
            var parent = b.addSubnode(root, named: FDT.buf("soc"))!
            for name in ["spi", "flash", "partitions", "partition@700000"] {
                let node = Array(name.utf8).withUnsafeBufferPointer { b.addSubnode(parent, named: $0) }!
                b.release(parent)
                parent = node
            }
            XCTAssertTrue(b.setString(parent, FDT.buf("status"), "disabled"))
            b.releaseAll()
        }
    }

    private func nvram(_ adtReg: [UInt8]) -> [UInt8] {
        let adt = SyntheticADT("device-tree")
        if !adtReg.isEmpty {
            adt.child("arm-io").child("spi1").child("spinor").child("anvram").bytes("reg", adtReg)
        }
        return TreeFixtures.edit(treeWithNVRAM()) { b in
            adt.withADT { XCTAssertTrue(FDTIdentity.setNVRAM(&b, adt: $0)) }
        }
    }

    private func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (UInt32($0) * 8)) & 0xff) } }

    func testTheNVRAMPartitionComesFromTheADT() {
        let out = nvram(le32(0x70_0000) + le32(0x10_0000))
        let path: StaticString = "/soc/spi/flash/partitions/partition@700000"
        TreeFixtures.withTree(out) { fdt in
            let node = fdt.node(atPath: path)!
            // one cell each: an offset into the flash, not a system address
            XCTAssertEqual(fdt.property(node, "reg")?.length, 8)
            XCTAssertEqual(fdt.property(node, "reg")?.u32(at: 0), 0x70_0000)
            XCTAssertEqual(fdt.property(node, "reg")?.u32(at: 1), 0x10_0000)
            XCTAssertEqual(String(decoding: fdt.property(node, "status")!.string, as: UTF8.self),
                           "okay")
        }
    }

    func testAPartitionSomewhereElseIsLeftDisabled() {
        let path: StaticString = "/soc/spi/flash/partitions/partition@700000"
        for reg in [le32(0x80_0000) + le32(0x10_0000),          // not where it should be
                    le32(0x70_0000) + le32(0x20_0000),          // bigger than a megabyte
                    []] {                                       // no such ADT node
            TreeFixtures.withTree(nvram(reg)) { fdt in
                let node = fdt.node(atPath: path)!
                XCTAssertNil(fdt.property(node, "reg"))
                XCTAssertEqual(String(decoding: fdt.property(node, "status")!.string, as: UTF8.self),
                               "disabled")
            }
        }
    }
}

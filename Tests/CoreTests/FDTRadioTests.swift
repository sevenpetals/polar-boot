// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// The per-machine data the carried tree cannot have: MAC addresses, radio
/// calibration, and which firmware version each coprocessor expects.
final class FDTRadioTests: XCTestCase {
    private let wifiMAC: [UInt8] = [0x1c, 0x91, 0x80, 0xc3, 0xda, 0xb8]
    private let btMAC: [UInt8] = [0x1c, 0x91, 0x80, 0xbb, 0x9c, 0x40]

    private func adt(firmware: String = "iBoot-8422.141.2") -> SyntheticADT {
        let root = SyntheticADT("device-tree")
        let chosen = root.child("chosen")
        chosen.string("firmware-version", firmware, padTo: 256)
        chosen.bytes("mac-address-wifi0", wifiMAC)
        chosen.bytes("mac-address-bluetooth0", btMAC)
        let armIO = root.child("arm-io")
        let wlan = armIO.child("wlan")
        // Apple's blob: eight bytes of something, then the SKU as a string.
        wlan.bytes("wifi-antenna-sku-info", [1, 0, 0, 0, 0, 0, 0, 0]
                                            + Array("X0".utf8) + [0, 0, 0, 0, 0, 0])
        wlan.bytes("wifi-calibration-msf", Array("BLOB".utf8) + [UInt8](repeating: 0x5a, count: 60))
        let bluetooth = armIO.child("bluetooth")
        bluetooth.bytes("bluetooth-taurus-calibration", [UInt8](repeating: 0xa5, count: 40))
        bluetooth.bytes("bluetooth-taurus-calibration-bf", [UInt8](repeating: 0xc3, count: 24))
        return root
    }

    /// Aliases for the three devices these fixups reach through.
    private func tree() -> [UInt8] {
        TreeFixtures.edit(TreeFixtures.emptyTree()) { b in
            let root = b.root
            let aliases = b.addSubnode(root, named: FDT.buf("aliases"))!
            XCTAssertTrue(b.setString(aliases, FDT.buf("wifi0"), "/soc/wifi"))
            XCTAssertTrue(b.setString(aliases, FDT.buf("bluetooth0"), "/soc/bluetooth"))
            XCTAssertTrue(b.setString(aliases, FDT.buf("dcp"), "/soc/dcp"))
            XCTAssertTrue(b.setString(aliases, FDT.buf("isp"), "/soc/isp"))
            XCTAssertTrue(b.setString(aliases, FDT.buf("gpu"), "/soc/gpu"))
            b.release(aliases)
            let soc = b.addSubnode(root, named: FDT.buf("soc"))!
            for name in ["wifi", "bluetooth", "dcp", "isp", "gpu"] {
                let node = Array(name.utf8).withUnsafeBufferPointer { b.addSubnode(soc, named: $0) }!
                b.release(node)
            }
            b.releaseAll()
        }
    }

    private func prepared(_ adt: SyntheticADT) -> [UInt8] {
        TreeFixtures.edit(tree()) { b in
            adt.withADT { a in
                XCTAssertTrue(FDTRadio.setMACAddresses(&b, adt: a))
                XCTAssertTrue(FDTRadio.setWiFi(&b, adt: a))
                XCTAssertTrue(FDTRadio.setBluetooth(&b, adt: a))
                XCTAssertTrue(FDTFirmware.setDeviceVersions(&b, adt: a))
            }
        }
    }

    private func bytes(_ tree: [UInt8], _ path: StaticString, _ name: StaticString) -> [UInt8]? {
        TreeFixtures.withTree(tree) { fdt in
            guard let node = fdt.node(atPath: path), let p = fdt.property(node, name) else { return nil }
            return Array(p.bytes)
        }
    }

    private func cells(_ tree: [UInt8], _ path: StaticString, _ name: StaticString) -> [UInt32] {
        TreeFixtures.withTree(tree) { fdt in
            guard let node = fdt.node(atPath: path), let p = fdt.property(node, name) else { return [] }
            var out: [UInt32] = []
            var i = 0
            while let v = p.u32(at: i) { out.append(v); i += 1 }
            return out
        }
    }

    func testTheWiFiMACGoesThroughAsItIs() {
        let out = prepared(adt())
        XCTAssertEqual(bytes(out, "/soc/wifi", "local-mac-address"), wifiMAC)
    }

    /// Broadcom's convention, and the one thing in here that is easy to get
    /// backwards without noticing.
    func testTheBluetoothAddressIsReversed() {
        let out = prepared(adt())
        XCTAssertEqual(bytes(out, "/soc/bluetooth", "local-bd-address"), btMAC.reversed())
    }

    func testTheAntennaSKUIsTheStringEightBytesIn() {
        let out = prepared(adt())
        XCTAssertEqual(bytes(out, "/soc/wifi", "apple,antenna-sku"), Array("X0\0".utf8))
    }

    func testTheCalibrationBlobsAreCopiedWhole() {
        let out = prepared(adt())
        XCTAssertEqual(bytes(out, "/soc/wifi", "brcm,cal-blob")?.count, 64)
        XCTAssertEqual(bytes(out, "/soc/bluetooth", "brcm,taurus-cal-blob")?.count, 40)
        XCTAssertEqual(bytes(out, "/soc/bluetooth", "brcm,taurus-bf-cal-blob")?.count, 24)
        XCTAssertEqual(bytes(out, "/soc/bluetooth", "brcm,taurus-cal-blob")?.first, 0xa5)
    }

    func testAMachineWithNoRadiosIsNotAFailure() {
        let out = prepared(SyntheticADT("device-tree"))
        XCTAssertNil(bytes(out, "/soc/wifi", "local-mac-address"))
        XCTAssertNil(bytes(out, "/soc/bluetooth", "brcm,taurus-cal-blob"))
    }

    // MARK: - the firmware versions

    func testEachCoprocessorGetsTheVersionAsCells() {
        let out = prepared(adt())                       // 13.5
        for device in ["/soc/dcp", "/soc/isp", "/soc/gpu"] as [StaticString] {
            XCTAssertEqual(cells(out, device, "apple,firmware-version"), [13, 5, 0])
            XCTAssertEqual(cells(out, device, "apple,firmware-compat"), [13, 5, 0])
        }
        XCTAssertEqual(cells(out, "/soc/gpu", "apple,firmware-abi"), [13, 5, 0])
    }

    /// 13.6.1 is a relabelled 13.5 as far as every one of these drivers is
    /// concerned, and that is the whole reason there are two properties.
    func testARelabelledReleaseReportsTheVersionItSpeaks() {
        let out = prepared(adt(firmware: "iBoot-8422.141.2.700.1"))   // 13.6.1
        XCTAssertEqual(cells(out, "/soc/isp", "apple,firmware-version"), [13, 6, 1])
        XCTAssertEqual(cells(out, "/soc/isp", "apple,firmware-compat"), [13, 5, 0])
    }

    /// A beta's version number has four components, and the third is 98 by
    /// convention — which is why the numbers are a column in the table and not
    /// something parsed out of "11.1 beta1".
    func testABetaHasFourComponents() {
        let out = prepared(adt(firmware: "iBoot-6723.60.62"))         // 11.1 beta1
        XCTAssertEqual(cells(out, "/soc/dcp", "apple,firmware-version"), [11, 0, 98, 1])
    }

    func testAFirmwareTheTableDoesNotKnowIsOneZeroCell() {
        let out = prepared(adt(firmware: "iBoot-99999.1.1"))
        XCTAssertEqual(cells(out, "/soc/gpu", "apple,firmware-version"), [0])
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The radios, which only Apple's tree can identify.
//
// A Broadcom part comes out of the factory needing its own calibration data,
// and Apple keeps it — along with the MAC addresses, which are per-machine and
// nowhere in the carried tree — in the ADT. Without them Wi-Fi comes up with a
// zero MAC and no calibration, which on the radio side means a device that
// associates badly or not at all.
//
// m1n1's `dt_set_mac_addresses`, `dt_set_wifi` and `dt_set_bluetooth`. The
// multi-touch calibration (`dt_set_multitouch`) is the same shape and is not
// here: it is for the machines with a Touch Bar, and this one has none.

enum FDTRadio {
    /// Both MAC addresses, from ADT `/chosen/mac-address-<alias>`. Bluetooth
    /// wants its six bytes the other way round, which is a Broadcom
    /// convention and not a mistake.
    static func setMACAddresses(_ builder: inout FDTBuilder, adt: ADT) -> Bool {
        guard let chosen = adt.node(atPath: "/chosen") else { return true }
        return address(&builder, adt, chosen, "bluetooth0", "local-bd-address", swap: true)
            && address(&builder, adt, chosen, "ethernet0", "local-mac-address", swap: false)
            && address(&builder, adt, chosen, "ethernet1", "local-mac-address", swap: false)
            && address(&builder, adt, chosen, "wifi0", "local-mac-address", swap: false)
    }

    /// The antenna the machine was built with, and the calibration blob for
    /// the radio behind it.
    static func setWiFi(_ builder: inout FDTBuilder, adt: ADT) -> Bool {
        guard let wlan = adt.node(atPath: "/arm-io/wlan"),
              let node = builder.node(atPath: "wifi0") else { return true }
        defer { builder.release(node) }

        if let info = adt.property(wlan, "wifi-antenna-sku-info"), info.length >= 16 {
            // The SKU is a short string eight bytes into the blob.
            let sku = UnsafeBufferPointer(rebasing: info.bytes[8..<info.length])
            var length = 0
            while length < sku.count && sku[length] != 0 { length += 1 }
            guard builder.setString(node, FDT.buf("apple,antenna-sku"),
                                    UnsafeBufferPointer(rebasing: sku[0..<length])) else { return false }
        }
        if let blob = adt.property(wlan, "wifi-calibration-msf"), blob.length > 0 {
            guard builder.setProperty(node, FDT.buf("brcm,cal-blob"), blob.bytes) else { return false }
        }
        return true
    }

    /// Bluetooth's two calibration blobs. A replaced module has neither, which
    /// m1n1 treats as a fact about the machine rather than an error.
    static func setBluetooth(_ builder: inout FDTBuilder, adt: ADT) -> Bool {
        guard let bluetooth = adt.node(atPath: "/arm-io/bluetooth"),
              let node = builder.node(atPath: "bluetooth0") else { return true }
        defer { builder.release(node) }
        return blob(&builder, adt, bluetooth, node,
                    "bluetooth-taurus-calibration-bf", "brcm,taurus-bf-cal-blob")
            && blob(&builder, adt, bluetooth, node,
                    "bluetooth-taurus-calibration", "brcm,taurus-cal-blob")
    }

    private static func address(_ builder: inout FDTBuilder, _ adt: ADT, _ chosen: ADT.Node,
                                _ alias: StaticString, _ property: StaticString,
                                swap: Bool) -> Bool {
        var name = NameBuffer("mac-address-")
        name.append(alias)
        guard let mac = name.withBuffer({ adt.property(chosen, name: $0) }), mac.length == 6,
              let node = builder.node(atPath: alias) else { return true }
        defer { builder.release(node) }
        var scratch: UInt64 = 0
        return withUnsafeMutableBytes(of: &scratch) { raw in
            let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            for i in 0..<6 { p[i] = mac.bytes[swap ? 5 - i : i] }
            return builder.setProperty(node, FDT.buf(property),
                                       UnsafeBufferPointer(start: p, count: 6))
        }
    }

    /// Straight through: the bytes Apple recorded, however many there are.
    private static func blob(_ builder: inout FDTBuilder, _ adt: ADT, _ source: ADT.Node,
                             _ node: FDTBuilder.NodeRef,
                             _ from: StaticString, _ to: StaticString) -> Bool {
        guard let blob = adt.property(source, from), blob.length > 0 else { return true }
        return builder.setProperty(node, FDT.buf(to), blob.bytes)
    }
}

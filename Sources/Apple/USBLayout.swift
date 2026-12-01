// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Where a USB-C port's windows sit relative to its DWC3, and what that says
// about which bring-up applies. Pure: the addresses come from the tree.
//
// Two layouts are known, both read from Apple's device trees:
//
//   * `atc` — t8103 and t8142. The USB2 PHY is `atc-phy` reg[0] at DWC3
//     +0x810000 and the pipehandler `usb-drd` reg[3] at +0x804000; `atc-phy`
//     reg[2] is the ACIOPHY core, whose POWER_CTRL `ATCPHY` wakes.
//   * `compact` — t8152 (M6). Everything moved into one 0x40000 block below
//     the DWC3: the USB2 PHY at -0x18000, the pipehandler at -0x1c000. The
//     `atc-phy` reg[2] window now also covers `dart-usb<n>` (its +0x20000 is
//     the DART), so the ACIOPHY sequence must never run against it.
//
// The register blocks themselves (USB2PHY_*, pipehandler, DWC3) are assumed
// to be the same on both; `usb probe` on the machine is what checks that.

enum USBLayout: Equatable {
    case atc
    case compact

    static func classify(dwc3: UInt64, usb2phy: UInt64, pipe: UInt64) -> USBLayout? {
        if usb2phy &- dwc3 == 0x81_0000 && pipe &- dwc3 == 0x80_4000 { return .atc }
        if dwc3 &- usb2phy == 0x1_8000 && dwc3 &- pipe == 0x1_c000 { return .compact }
        return nil
    }

    /// Whether the ACIOPHY core (`ATCPHY`) may be touched on this layout.
    var hasACIOCore: Bool { self == .atc }

    /// The power domains a port's USB2 side hangs off under `pmgr2`, named per
    /// ATC instance. `ATC#_COMMON` (the ACIO block that gates the ATC register
    /// space, incl. usb2phy) is deliberately NOT here: iBoot leaves it ON
    /// (PS 0x3ff), and driving setPower on it — its PS lives in the main
    /// 0x300700xxx block, unlike USB/USB_AON at 0x308290xxx — turns it OFF
    /// (0x300), which then faults the first usb2phy read. Leave it as iBoot set
    /// it and only power the USB domains.
    static let pmgr2Domains: [StaticString] = ["ATC#_USB_AON", "ATC#_USB"]

    /// `template` with its `#` replaced by the port digit, as ASCII bytes.
    static func domainName(_ template: StaticString, port: Int) -> [UInt8] {
        var out: [UInt8] = []
        template.withUTF8Buffer { t in
            for c in t { out.append(c == UInt8(ascii: "#") ? UInt8(ascii: "0") &+ UInt8(port) : c) }
        }
        return out
    }
}

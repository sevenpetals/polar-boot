// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Which macOS a machine last booted, worked out the way m1n1 works it out.
//
// iBoot leaves its own build string in the ADT and nothing else: the version
// number a human would recognise is not on the machine at all, it is a table
// somebody maintains by hand. Two properties in `/chosen` carry both into the
// payload, where the Asahi installer reads them back to decide whether this
// firmware is one it knows how to deal with.
//
// The table is m1n1's `fw_versions` (firmware.c), flattened: the iBoot string,
// a NUL, the version it belongs to, a NUL, the same version as dotted numbers,
// a NUL. Order is load-bearing — three builds appear twice, and m1n1 takes the
// first match, so a later beta must not shadow the release that shipped the
// same iBoot.
//
// The numbers are a third column and not derived from the version string
// because they cannot be: "11.1 beta1" is <11 0 98 1>, and the 98 is a
// convention nobody would guess. The coprocessors want them — dcp, isp and the
// GPU each get `apple,firmware-version` as cells, and each has its own short
// list of versions whose *compatible* firmware is an earlier one.

struct FirmwareVersion {
    /// iBoot's build string, verbatim from the ADT.
    let iboot: UnsafeBufferPointer<UInt8>
    /// The macOS version that build belongs to, `unknown` if the table has
    /// never heard of it — which is not an error, just a newer machine than
    /// the table.
    let version: UnsafeBufferPointer<UInt8>
    /// The same version as dotted numbers — "13.5.0", "11.0.98.1" — which is
    /// what a coprocessor node wants, one cell each.
    let numbers: UnsafeBufferPointer<UInt8>

    static var unknown: UnsafeBufferPointer<UInt8> { FDT.buf("unknown") }
    /// m1n1's `V_UNKNOWN` slot: one cell, zero.
    static var unknownNumbers: UnsafeBufferPointer<UInt8> { FDT.buf("0") }

    /// What the installed OS booted with, from ADT `/chosen/firmware-version`.
    static func os(_ adt: ADT) -> FirmwareVersion? {
        guard let chosen = adt.node(atPath: "/chosen"),
              let p = adt.property(chosen, "firmware-version") else { return nil }
        return detect(p.string)
    }

    /// The system (recovery) firmware, from `system-firmware-version`. m1n1
    /// reports both because they drift apart: this one is whatever the last
    /// full macOS installer wrote, and it is the one that decides what the
    /// hardware actually does.
    static func system(_ adt: ADT) -> FirmwareVersion? {
        guard let chosen = adt.node(atPath: "/chosen"),
              let p = adt.property(chosen, "system-firmware-version") else { return nil }
        return detect(p.string)
    }

    static func detect(_ iboot: UnsafeBufferPointer<UInt8>) -> FirmwareVersion {
        guard let found = lookup(iboot) else {
            return FirmwareVersion(iboot: iboot, version: unknown, numbers: unknownNumbers)
        }
        return FirmwareVersion(iboot: iboot, version: found.version, numbers: found.numbers)
    }

    /// The entry whose macOS version is spelled `version`, for the tables of
    /// "this firmware's compatible version is an earlier one".
    static func named(_ version: StaticString) -> FirmwareVersion? {
        version.withUTF8Buffer { wanted -> FirmwareVersion? in
            scan { build, name, numbers in
                FDT.equals(name, wanted)
                    ? FirmwareVersion(iboot: build, version: name, numbers: numbers) : nil
            }
        }
    }

    /// The version numbers as device-tree cells, the way m1n1's
    /// `firmware_set_fdt` writes them: one big-endian cell per component.
    func setCells(_ builder: inout FDTBuilder, _ node: FDTBuilder.NodeRef,
                  _ property: UnsafeBufferPointer<UInt8>) -> Bool {
        var first = true
        var value: UInt32 = 0
        var digits = 0
        for index in 0...numbers.count {
            let byte = index < numbers.count ? numbers[index] : UInt8(ascii: ".")
            if byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") {
                value = value * 10 + UInt32(byte - UInt8(ascii: "0"))
                digits += 1
                continue
            }
            guard digits > 0 else { continue }
            let ok = first ? builder.setU32(node, property, value)
                           : builder.appendU32(node, property, value)
            guard ok else { return false }
            first = false
            value = 0
            digits = 0
        }
        return !first
    }

    private static func lookup(_ iboot: UnsafeBufferPointer<UInt8>)
            -> (version: UnsafeBufferPointer<UInt8>, numbers: UnsafeBufferPointer<UInt8>)? {
        scan { build, version, numbers in
            FDT.equals(build, iboot) ? (version, numbers) : nil
        }
    }

    /// Walk the table, first match wins. What comes back points into `table`,
    /// which is in rodata and outlives everything — so handing a slice of it
    /// back out of `withUTF8Buffer` is safe, even though the closure's buffer
    /// is nominally scoped.
    private static func scan<R>(_ match: (UnsafeBufferPointer<UInt8>, UnsafeBufferPointer<UInt8>,
                                         UnsafeBufferPointer<UInt8>) -> R?) -> R? {
        table.withUTF8Buffer { blob -> R? in
            var at = 0
            while at < blob.count {
                var build = at
                while build < blob.count && blob[build] != 0 { build += 1 }
                var version = build + 1
                while version < blob.count && blob[version] != 0 { version += 1 }
                var numbers = version + 1
                while numbers < blob.count && blob[numbers] != 0 { numbers += 1 }
                if let found = match(UnsafeBufferPointer(rebasing: blob[at..<build]),
                                     UnsafeBufferPointer(rebasing: blob[(build + 1)..<version]),
                                     UnsafeBufferPointer(rebasing: blob[(version + 1)..<numbers])) {
                    return found
                }
                at = numbers + 1
            }
            return nil
        }
    }

    /// m1n1's `fw_versions`, in m1n1's order. The `V_UNKNOWN` slot is not
    /// here: it is the fallback, and `unknown` spells it.
    static let table: StaticString = """
        iBoot-6603.110.6.3\u{0}11.0 beta\u{0}10.98.1\u{0}\
        iBoot-6671.0.0.0.6\u{0}11.0 beta3\u{0}10.98.3\u{0}\
        iBoot-6723.0.0.141.6\u{0}11.0 beta4\u{0}10.98.4\u{0}\
        iBoot-6723.40.26.151.1\u{0}11.0 beta5\u{0}10.98.5\u{0}\
        iBoot-6723.40.67.0.1\u{0}11.0 beta6\u{0}10.98.6\u{0}\
        iBoot-6723.40.86.0.5\u{0}11.0 beta7\u{0}10.98.7\u{0}\
        iBoot-6723.40.120.0.2\u{0}11.0 beta9\u{0}10.98.9\u{0}\
        iBoot-6723.40.151\u{0}11.0 beta10\u{0}10.98.10\u{0}\
        iBoot-6723.41.11\u{0}11.0\u{0}11.0.0\u{0}\
        iBoot-6723.50.2\u{0}11.0.1\u{0}11.0.1\u{0}\
        iBoot-6723.60.62\u{0}11.1 beta1\u{0}11.0.98.1\u{0}\
        iBoot-6723.61.3\u{0}11.1\u{0}11.1.0\u{0}\
        iBoot-6723.80.14\u{0}11.2 beta1\u{0}11.1.98.1\u{0}\
        iBoot-6723.80.17\u{0}11.2 beta2\u{0}11.1.98.2\u{0}\
        iBoot-6723.81.1\u{0}11.2\u{0}11.2.0\u{0}\
        iBoot-6723.100.321\u{0}11.3 beta1\u{0}11.2.98.1\u{0}\
        iBoot-6723.100.337.121.1\u{0}11.3 beta2\u{0}11.2.98.2\u{0}\
        iBoot-6723.100.360\u{0}11.3 beta3\u{0}11.2.98.3\u{0}\
        iBoot-6723.101.3\u{0}11.3 beta4\u{0}11.2.98.4\u{0}\
        iBoot-6723.101.4\u{0}11.3\u{0}11.3.0\u{0}\
        iBoot-6723.120.33.0.1\u{0}11.4 beta1\u{0}11.3.98.1\u{0}\
        iBoot-6723.120.35\u{0}11.4 beta2\u{0}11.3.98.2\u{0}\
        iBoot-6723.120.36\u{0}11.4\u{0}11.4.0\u{0}\
        iBoot-6723.120.36.131.1\u{0}11.5 beta3\u{0}11.4.98.3\u{0}\
        iBoot-6723.140.1\u{0}11.5 beta4\u{0}11.4.98.4\u{0}\
        iBoot-6723.140.2\u{0}11.5\u{0}11.5.0\u{0}\
        iBoot-7429.0.72.0.3\u{0}12.0 beta\u{0}11.98.1\u{0}\
        iBoot-7429.0.133.121.1\u{0}12.0 beta2\u{0}11.98.2\u{0}\
        iBoot-7429.0.181.131.1\u{0}12.0 beta3\u{0}11.98.3\u{0}\
        iBoot-7429.0.207.141.1\u{0}12.0 beta4\u{0}11.98.4\u{0}\
        iBoot-7429.30.8.0.4\u{0}12.0 beta5\u{0}11.98.5\u{0}\
        iBoot-7429.40.38\u{0}12.0 beta6\u{0}11.98.6\u{0}\
        iBoot-7429.40.68\u{0}12.0 beta7\u{0}11.98.7\u{0}\
        iBoot-7429.40.84.181.1\u{0}12.0 beta8\u{0}11.98.8\u{0}\
        iBoot-7429.40.92.0.5\u{0}12.0 beta9\u{0}11.98.9\u{0}\
        iBoot-7429.41.4\u{0}12.0 beta10\u{0}11.98.10\u{0}\
        iBoot-7429.30.65\u{0}12.0\u{0}12.0.0\u{0}\
        iBoot-7429.41.4\u{0}12.0.1 RC\u{0}12.0.0.1\u{0}\
        iBoot-7429.41.5\u{0}12.0.1\u{0}12.0.1\u{0}\
        iBoot-7429.60.27.0.1\u{0}12.1 beta\u{0}12.0.98.1\u{0}\
        iBoot-7429.60.41\u{0}12.1 beta2\u{0}12.0.98.2\u{0}\
        iBoot-7429.60.47\u{0}12.1 beta3\u{0}12.0.98.3\u{0}\
        iBoot-7429.61.2\u{0}12.1\u{0}12.1.0\u{0}\
        iBoot-7429.80.17\u{0}12.2 beta\u{0}12.1.98.1\u{0}\
        iBoot-7429.80.33\u{0}12.2 beta2\u{0}12.1.98.2\u{0}\
        iBoot-7429.81.3\u{0}12.2\u{0}12.2.0\u{0}\
        iBoot-7459.100.487.115.1\u{0}12.3 beta\u{0}12.2.98.1\u{0}\
        iBoot-7459.100.494.121.1\u{0}12.3 beta2\u{0}12.2.98.2\u{0}\
        iBoot-7459.100.504.0.1\u{0}12.3 beta3\u{0}12.2.98.3\u{0}\
        iBoot-7459.101.2\u{0}12.3\u{0}12.3.0\u{0}\
        iBoot-7459.101.3\u{0}12.3.1\u{0}12.3.1\u{0}\
        iBoot-7459.120.39.111.1\u{0}12.4 beta\u{0}12.3.98.1\u{0}\
        iBoot-7459.120.45.0.4\u{0}12.4 beta2\u{0}12.3.98.2\u{0}\
        iBoot-7459.120.56.0.2\u{0}12.4 beta3\u{0}12.3.98.3\u{0}\
        iBoot-7459.121.2\u{0}12.4 beta4\u{0}12.3.98.4\u{0}\
        iBoot-7459.121.3\u{0}12.4\u{0}12.4.0\u{0}\
        iBoot-7459.140.8\u{0}12.5 beta\u{0}12.4.98.1\u{0}\
        iBoot-7459.140.10\u{0}12.5 beta2\u{0}12.4.98.2\u{0}\
        iBoot-7459.140.12.0.1\u{0}12.5 beta3\u{0}12.4.98.3\u{0}\
        iBoot-7459.140.15\u{0}12.5 beta4\u{0}12.4.98.4\u{0}\
        iBoot-7459.141.1\u{0}12.5\u{0}12.5.0\u{0}\
        iBoot-7459.141.1.700.1\u{0}12.6.8\u{0}12.6.8\u{0}\
        iBoot-7459.141.1.701.1\u{0}12.7.1\u{0}12.7.1\u{0}\
        iBoot-8419.0.42.111.3\u{0}13.0 beta\u{0}12.98.1\u{0}\
        iBoot-8419.0.79.0.2\u{0}13.0 beta2\u{0}12.98.2\u{0}\
        iBoot-8419.0.113.0.1\u{0}13.0 beta3\u{0}12.98.3\u{0}\
        iBoot-8419.0.151.0.1\u{0}13.0 beta4\u{0}12.98.4\u{0}\
        iBoot-8419.40.2.0.5\u{0}13.0 beta5\u{0}12.98.5\u{0}\
        iBoot-8419.40.33.0.1\u{0}13.0 beta6\u{0}12.98.6\u{0}\
        iBoot-8419.40.75\u{0}13.0 beta7\u{0}12.98.7\u{0}\
        iBoot-8419.40.95.0.1\u{0}13.0 beta8\u{0}12.98.8\u{0}\
        iBoot-8419.40.102.0.2\u{0}13.0 beta9\u{0}12.98.9\u{0}\
        iBoot-8419.41.6\u{0}13.0 beta10\u{0}12.98.10\u{0}\
        iBoot-8419.41.10\u{0}13.0\u{0}13.0.0\u{0}\
        iBoot-8419.60.31\u{0}13.1 beta\u{0}13.0.98.1\u{0}\
        iBoot-8419.60.38.0.1\u{0}13.1 beta2\u{0}13.0.98.2\u{0}\
        iBoot-8419.60.44\u{0}13.1\u{0}13.1.0\u{0}\
        iBoot-8419.80.3\u{0}13.2 beta\u{0}13.1.98.1\u{0}\
        iBoot-8419.80.4.0.1\u{0}13.2 beta2\u{0}13.1.98.2\u{0}\
        iBoot-8419.80.7\u{0}13.2\u{0}13.2.0\u{0}\
        iBoot-8422.100.610.0.1\u{0}13.3 beta\u{0}13.2.98.1\u{0}\
        iBoot-8422.100.640.505.1\u{0}13.3 beta2\u{0}13.2.98.2\u{0}\
        iBoot-8422.100.645.0.1\u{0}13.3 beta3\u{0}13.2.98.3\u{0}\
        iBoot-8422.100.650\u{0}13.3\u{0}13.3.0\u{0}\
        iBoot-8422.120.33\u{0}13.4 beta\u{0}13.3.98.1\u{0}\
        iBoot-8422.120.55\u{0}13.4 beta2\u{0}13.3.98.2\u{0}\
        iBoot-8422.120.65\u{0}13.4 beta3\u{0}13.3.98.3\u{0}\
        iBoot-8422.121.1\u{0}13.4\u{0}13.4.0\u{0}\
        iBoot-8422.121.3.1.1\u{0}13.4.1\u{0}13.4.1\u{0}\
        iBoot-8422.140.18.0.2\u{0}13.5 beta\u{0}13.4.98.1\u{0}\
        iBoot-8422.140.32\u{0}13.5 beta2\u{0}13.4.98.2\u{0}\
        iBoot-8422.140.46.505.1\u{0}13.5 beta3\u{0}13.4.98.3\u{0}\
        iBoot-8422.140.50.0.2\u{0}13.5 beta4\u{0}13.4.98.4\u{0}\
        iBoot-8422.141.1\u{0}13.5 beta5\u{0}13.4.98.5\u{0}\
        iBoot-8422.141.2\u{0}13.5\u{0}13.5.0\u{0}\
        iBoot-8422.141.2.700.1\u{0}13.6.1\u{0}13.6.1\u{0}\
        iBoot-8419.0.42.111.3\u{0}14.0 beta\u{0}13.98.1\u{0}\
        iBoot-10151.0.156.505.1\u{0}14.0 beta2\u{0}13.98.2\u{0}\
        iBoot-10151.0.172.0.3\u{0}14.0 beta3\u{0}13.98.3\u{0}\
        iBoot-10151.0.255.0.4\u{0}14.0 beta4\u{0}13.98.4\u{0}\
        iBoot-10151.0.305.0.1\u{0}14.0 beta5\u{0}13.98.5\u{0}\
        iBoot-10151.1.1\u{0}14.0\u{0}14.0.0\u{0}\
        iBoot-10151.40.132\u{0}14.1 beta\u{0}14.0.98.1\u{0}\
        iBoot-10151.40.171.501.2\u{0}14.1 beta2\u{0}14.0.98.2\u{0}\
        iBoot-10151.41.10\u{0}14.1 beta3\u{0}14.0.98.3\u{0}\
        iBoot-10151.41.12\u{0}14.1\u{0}14.1.0\u{0}\
        iBoot-10151.60.43\u{0}14.2 beta\u{0}14.1.98.1\u{0}\
        iBoot-10151.60.55\u{0}14.2 beta2\u{0}14.1.98.2\u{0}\
        iBoot-10151.60.56\u{0}14.2 beta3\u{0}14.1.98.3\u{0}\
        iBoot-10151.61.4\u{0}14.2\u{0}14.2.0\u{0}\
        iBoot-10151.80.6\u{0}14.3 beta\u{0}14.2.98.1\u{0}\
        iBoot-10151.80.20\u{0}14.3 beta2\u{0}14.2.98.2\u{0}\
        iBoot-10151.81.1\u{0}14.3\u{0}14.3.0\u{0}\
        iBoot-10151.100.738.0.1\u{0}14.4 beta\u{0}14.3.98.1\u{0}\
        iBoot-10151.100.753\u{0}14.4 beta2\u{0}14.3.98.2\u{0}\
        iBoot-10151.100.756\u{0}14.4 beta3\u{0}14.3.98.3\u{0}\
        iBoot-10151.101.2.501.1\u{0}14.4 beta4\u{0}14.3.98.4\u{0}\
        iBoot-10151.101.3\u{0}14.4\u{0}14.4.0\u{0}\
        iBoot-10151.120.115.0.4\u{0}14.5 beta\u{0}14.4.98.1\u{0}\
        iBoot-10151.120.136\u{0}14.5 beta2\u{0}14.4.98.2\u{0}\
        iBoot-10151.120.136.501.1\u{0}14.5 beta3\u{0}14.4.98.3\u{0}\
        iBoot-10151.121.1\u{0}14.5\u{0}14.5.0\u{0}\
        iBoot-10151.140.18\u{0}14.6 beta\u{0}14.5.98.1\u{0}\
        iBoot-10151.140.19\u{0}14.6\u{0}14.6.0\u{0}\
        iBoot-10151.140.19.700.2\u{0}14.7\u{0}14.7.0\u{0}\
        iBoot-11881.0.80.0.2\u{0}15.0 beta\u{0}14.98.1\u{0}\
        iBoot-11881.0.193.501.1\u{0}15.0 beta2\u{0}14.98.2\u{0}\
        iBoot-11881.0.224.0.2\u{0}15.0 beta3\u{0}14.98.3\u{0}\
        iBoot-11881.0.285.0.3\u{0}15.0 beta4\u{0}14.98.4\u{0}\
        iBoot-11881.0.344.0.5\u{0}15.0 beta5\u{0}14.98.5\u{0}\
        iBoot-11881.1.1\u{0}15.0\u{0}15.0.0\u{0}\
        iBoot-11881.0.285.0.3\u{0}15.1 beta \u{0}15.0.98.1\u{0}\
        iBoot-11881.40.88\u{0}15.1 beta2\u{0}15.0.98.2\u{0}\
        iBoot-11881.40.128\u{0}15.1 beta4\u{0}15.0.98.4\u{0}\
        iBoot-11881.40.153\u{0}15.1 beta5\u{0}15.0.98.5\u{0}\
        iBoot-11881.41.3\u{0}15.1 beta6\u{0}15.0.98.6\u{0}\
        iBoot-11881.41.5\u{0}15.1\u{0}15.1.0\u{0}\
        iBoot-11881.60.577.0.2\u{0}15.2 beta\u{0}15.1.98.1\u{0}\
        iBoot-11881.60.606\u{0}15.2 beta2\u{0}15.1.98.2\u{0}\
        iBoot-11881.60.608.501.1\u{0}15.2 beta3\u{0}15.1.98.3\u{0}\
        iBoot-11881.61.2.0.1\u{0}15.2 beta4\u{0}15.1.98.4\u{0}\
        iBoot-11881.61.3\u{0}15.2\u{0}15.2.0\u{0}\
        iBoot-11881.80.44\u{0}15.3 beta\u{0}15.2.98.1\u{0}\
        iBoot-11881.80.54.0.2\u{0}15.3 beta2\u{0}15.2.98.2\u{0}\
        iBoot-11881.81.2\u{0}15.3\u{0}15.3.0\u{0}\
        iBoot-11881.81.4\u{0}15.3.1\u{0}15.3.1\u{0}\
        iBoot-11881.100.964.0.1\u{0}15.4 beta\u{0}15.3.98.1\u{0}\
        iBoot-11881.100.991.505.1\u{0}15.4 beta2\u{0}15.3.98.2\u{0}\
        iBoot-11881.100.993\u{0}15.4 beta3\u{0}15.3.98.3\u{0}\
        iBoot-11881.101.1\u{0}15.4\u{0}15.4.0\u{0}\
        iBoot-11881.120.91.0.1\u{0}15.5 beta\u{0}15.4.98.1\u{0}\
        iBoot-11881.120.111.0.1\u{0}15.5 beta2\u{0}15.4.98.2\u{0}\
        iBoot-11881.120.116.501.1\u{0}15.5 beta3\u{0}15.4.98.3\u{0}\
        iBoot-11881.121.1\u{0}15.5\u{0}15.5.0\u{0}\
        iBoot-11881.140.89\u{0}15.6 beta\u{0}15.5.98.1\u{0}\
        iBoot-11881.140.90.0.1\u{0}15.6 beta2\u{0}15.5.98.2\u{0}\
        iBoot-11881.140.95\u{0}15.6 beta3\u{0}15.5.98.3\u{0}\
        iBoot-11881.140.96\u{0}15.6\u{0}15.6.0\u{0}\
        iBoot-13822.0.88.511.1\u{0}26.0 beta \u{0}15.98.1\u{0}\
        iBoot-13822.0.166.0.1\u{0}26.0 beta2\u{0}15.98.2\u{0}\
        iBoot-13822.0.194.0.3\u{0}26.0 beta3\u{0}15.98.3\u{0}\
        iBoot-13822.0.233\u{0}26.0 beta4\u{0}15.98.4\u{0}\
        iBoot-13822.0.277.0.3\u{0}26.0 beta5\u{0}15.98.5\u{0}\
        iBoot-13822.1.2\u{0}26.0\u{0}26.0.0\u{0}\
        iBoot-13822.40.85\u{0}26.1 beta\u{0}26.0.98.1\u{0}\
        iBoot-13822.40.107.0.1\u{0}26.1 beta2\u{0}26.0.98.2\u{0}\
        iBoot-13822.40.110\u{0}26.1 beta3\u{0}26.0.98.3\u{0}\
        iBoot-13822.41.1\u{0}26.1\u{0}26.1.0\u{0}\
        iBoot-13822.60.24.501.1\u{0}26.2 beta\u{0}26.1.98.1\u{0}\
        iBoot-13822.60.24.0.4\u{0}26.2 beta2\u{0}26.1.98.2\u{0}\
        iBoot-13822.61.10\u{0}26.2\u{0}26.2.0\u{0}\
        iBoot-13822.80.393\u{0}26.3 beta\u{0}26.2.98.1\u{0}\
        iBoot-13822.80.406\u{0}26.3 beta2\u{0}26.2.98.2\u{0}\
        iBoot-13822.81.10\u{0}26.3\u{0}26.3.0\u{0}\
        mBoot-18000.101.7\u{0}26.4\u{0}26.4.0\u{0}
        """
}

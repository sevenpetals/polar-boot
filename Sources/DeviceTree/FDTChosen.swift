// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// What `/chosen` says about the machine rather than about the boot.
//
// `DeviceTreePreparation` already writes the parts that are ours to decide —
// the initrd, the command line, the framebuffer. These are the parts that are
// Apple's to state and ours only to carry across: which firmware this machine
// last booted, the entropy iBoot left for us, and which keyboard is under the
// lid. Linux and the Asahi installer read all of it back, and none of it is
// derivable from the tree we were handed: it comes out of the ADT.
//
// Straight ports of `dt_set_chosen`'s tail, `dt_set_rng_seed_adt` and
// `dt_set_ipd` in m1n1's kboot.c. A missing ADT property is not an error
// here: m1n1 bails, but refusing to hand the machine on because nobody wrote
// down the keyboard layout is worse than handing it on without one.

enum FDTChosen {
    /// `asahi,iboot1-version` and friends: what the last two firmwares were.
    /// m1n1 only writes the system-firmware pair on Macs, because that is
    /// where the two firmwares are separate things.
    static func setFirmwareVersions(_ builder: inout FDTBuilder, adt: ADT) -> Bool {
        guard let chosen = builder.node(atPath: "/chosen") else { return false }
        defer { builder.release(chosen) }

        if isMac(adt), let system = FirmwareVersion.system(adt) {
            guard builder.setString(chosen, FDT.buf("asahi,iboot1-version"), system.iboot),
                  builder.setString(chosen, FDT.buf("asahi,system-fw-version"), system.version)
            else { return false }
        }
        if let os = FirmwareVersion.os(adt) {
            guard builder.setString(chosen, FDT.buf("asahi,iboot2-version"), os.iboot),
                  builder.setString(chosen, FDT.buf("asahi,os-fw-version"), os.version)
            else { return false }
        }
        // The stage-2 loader's own identity. m1n1 writes its git describe
        // here; we are not m1n1, so we write ours, and this is the one
        // property in the tree that says which loader the machine ran.
        return builder.setString(chosen, FDT.buf("asahi,m1n1-stage2-version"), Build.version)
    }

    /// The randomness iBoot left in the ADT, handed on as `rng-seed` and
    /// `kaslr-seed`.
    ///
    /// m1n1 asks the SEP first and only falls back to this; we have no SEP
    /// driver, so we take iBoot's 64 bytes. Linux wants 64 bytes of bootloader
    /// seed before it will call its CRNG initialised, which is exactly how
    /// much there is, so the KASLR seed has to reuse the first eight of them —
    /// `mix` (the kernel virtual base, which KASLR itself chose) is stirred in
    /// so at least the two properties are not copies of each other.
    static func setSeeds(_ builder: inout FDTBuilder, adt: ADT, mix: UInt64) -> Bool {
        guard let node = adt.node(atPath: "/chosen"),
              let seed = adt.property(node, "random-seed"), seed.length > 0 else { return true }
        guard let chosen = builder.node(atPath: "/chosen") else { return false }
        defer { builder.release(chosen) }

        if let first = seed.u64 {
            guard builder.setU64(chosen, FDT.buf("kaslr-seed"), first ^ mix) else { return false }
        }
        return builder.setProperty(chosen, FDT.buf("rng-seed"), seed.bytes)
    }

    /// `asahi,kblang-code`: which national keyboard is fitted, as a number
    /// only Apple's calibration blob knows.
    ///
    /// m1n1 also writes `apple,keyboard-layout-id` and `hid-country-code` on
    /// whatever the `keyboard` alias names. Nothing aliases a keyboard in the
    /// trees this machine is handed, so that half is not ported yet; it needs
    /// m1n1's 256-entry country-code table and a tree to try it on.
    static func setKeyboardLayout(_ builder: inout FDTBuilder, adt: ADT) -> Bool {
        var ipd = adt.node(atPath: "/arm-io/spi3/ipd")
        if ipd == nil { ipd = adt.node(atPath: "/arm-io/dockchannel-mtp/mtp-transport/keyboard") }
        guard let ipd,
              let kblang = adt.property(ipd, "kblang-calibration"), kblang.length >= 2
        else { return true }

        guard let chosen = builder.node(atPath: "/chosen") else { return false }
        defer { builder.release(chosen) }
        return builder.setU32(chosen, FDT.buf("asahi,kblang-code"), UInt32(kblang.bytes[1]))
    }

    /// m1n1's `is_mac`, and by the same crude test: the model string.
    static func isMac(_ adt: ADT) -> Bool {
        guard let model = adt.property(adt.root, "model")?.string else { return false }
        let mac = FDT.buf("Mac")
        guard model.count >= mac.count else { return false }
        for start in 0...(model.count - mac.count) {
            var same = true
            for i in 0..<mac.count where model[start + i] != mac[i] { same = false; break }
            if same { return true }
        }
        return false
    }
}

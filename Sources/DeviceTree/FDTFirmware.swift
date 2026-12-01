// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Which firmware version each coprocessor is expecting.
//
// The display controller, the ISP and the GPU all run firmware that shipped
// with the installed macOS, and their drivers refuse to talk to a version they
// do not know. So each node is told twice: `apple,firmware-version` is what is
// actually on the machine, and `apple,firmware-compat` is the version whose
// protocol it speaks — usually the same, except where Apple shipped a build
// that behaves like an older one, and each device has its own short list of
// those.
//
// m1n1's `dt_set_dcp_firmware` (kboot.c), the head of `dt_set_isp_fwdata`, and
// the middle of `dt_set_gpu` in kboot_gpu.c. The lists are written out one line
// each rather than as a table, because a table wants an array and this runs
// where there is no allocator.

enum FDTFirmware {
    static func setDeviceVersions(_ builder: inout FDTBuilder, adt: ADT) -> Bool {
        guard let os = FirmwareVersion.os(adt) else { return true }

        /// `os`, unless it is `from`, in which case the table's `to`.
        func speaks(_ from: StaticString, _ to: StaticString,
                    _ current: FirmwareVersion) -> FirmwareVersion {
            guard FDT.equals(os.version, from), let found = FirmwareVersion.named(to) else {
                return current
            }
            return found
        }

        var dcp = os
        dcp = speaks("12.3.1", "12.3", dcp)
        dcp = speaks("12.4", "12.3", dcp)
        dcp = speaks("13.5 beta4", "13.5", dcp)
        dcp = speaks("13.6.1", "13.5", dcp)
        guard stamp(&builder, "dcp", os, dcp) else { return false }

        var isp = os
        isp = speaks("13.6.1", "13.5", isp)
        guard stamp(&builder, "isp", os, isp) else { return false }

        guard let gpu = gpuCompatible(adt) else { return true }
        guard stamp(&builder, "gpu", os, gpu) else { return false }

        // The GPU wants the compatible version a third time, under the name
        // the driver's ABI check reads.
        guard let node = builder.node(atPath: "gpu") else { return true }
        defer { builder.release(node) }
        return gpu.setCells(&builder, node, FDT.buf("apple,firmware-abi"))
    }

    /// The firmware version the GPU's *protocol* is, which is not always the
    /// one on the machine. It decides the ABI stamp and, because the init data
    /// is laid out per version, the size of the three buffers the driver is
    /// handed — so `FDTGPU` needs the same answer and this is the one copy.
    static func gpuCompatible(_ adt: ADT) -> FirmwareVersion? {
        guard let os = FirmwareVersion.os(adt) else { return nil }
        func speaks(_ from: StaticString, _ to: StaticString,
                    _ current: FirmwareVersion) -> FirmwareVersion {
            guard FDT.equals(os.version, from), let found = FirmwareVersion.named(to) else {
                return current
            }
            return found
        }
        var gpu = os
        gpu = speaks("12.3.1", "12.3", gpu)
        gpu = speaks("13.5 beta4", "13.5", gpu)
        gpu = speaks("13.6.1", "13.5", gpu)
        return gpu
    }

    private static func stamp(_ builder: inout FDTBuilder, _ alias: StaticString,
                              _ version: FirmwareVersion, _ compatible: FirmwareVersion) -> Bool {
        guard let node = builder.node(atPath: alias) else { return true }
        defer { builder.release(node) }
        return version.setCells(&builder, node, FDT.buf("apple,firmware-version"))
            && compatible.setCells(&builder, node, FDT.buf("apple,firmware-compat"))
    }
}

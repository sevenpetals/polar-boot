// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The DCPAV dictionaries the firmware streams to the AP around a plug: it
// calls setDCPAVPropStart(length), then setDCPAVPropChunk(data, offset) over
// and over, then setDCPAVPropEnd(key). This reassembles each blob and keeps
// the three the mode pick needs — PreferredTimingElements, TimingElements and
// the global ColorElements — for DCPAVMode to parse.
//
// DCPAV mode/color/property store parsed from D126/D127/D128 callbacks.
// Pure logic, host-testable with
// OSSerialize/DCPAVMode.

final class DCPAVStore {
    private var cur: [UInt8] = []
    private(set) var preferred: [UInt8] = []
    private(set) var timings: [UInt8] = []
    private(set) var colors: [UInt8] = []

    /// Start a blob of `length` bytes (capped at 4 MiB, as the oracle does).
    func start(length: Int) {
        cur = [UInt8](repeating: 0, count: max(0, min(length, 4 << 20)))
    }

    /// Copy one chunk into the blob at `offset`.
    func chunk(_ data: UnsafeRawBufferPointer, offset: Int, length: Int) {
        guard offset >= 0 else { return }
        let n = min(length, data.count)
        var i = 0
        while i < n && offset + i < cur.count { cur[offset + i] = data[i]; i += 1 }
    }

    /// Finish the blob and file it under its key (a 0x40-byte char field).
    func end(key: UnsafeRawBufferPointer) {
        if matches(key, "PreferredTimingElements") { preferred = cur }
        else if matches(key, "TimingElements") { timings = cur }
        else if matches(key, "ColorElements") { colors = cur }
        cur = []
    }

    private func matches(_ key: UnsafeRawBufferPointer, _ name: StaticString) -> Bool {
        var ok = true
        name.withUTF8Buffer { s in
            guard key.count >= s.count else { ok = false; return }
            for i in 0..<s.count where key[i] != s[i] { ok = false; return }
            // The key is a fixed char[0x40]; the name ends at a NUL or the end.
            if s.count < key.count && key[s.count] != 0 { ok = false }
        }
        return ok
    }

    /// Pick a mode from what has been collected, or nil if nothing fits.
    func pick(maxWidth: UInt32 = .max, maxHeight: UInt32 = .max, tunnelCount: Int = 1,
              timingOverride: Int = -1, colorOverride: Int = -1) -> HDMIMode? {
        preferred.withUnsafeBytes { p in
            timings.withUnsafeBytes { t in
                colors.withUnsafeBytes { c in
                    DCPAVMode.pick(preferred: preferred.isEmpty ? nil : p,
                                   timings: timings.isEmpty ? nil : t,
                                   colors: colors.isEmpty ? nil : c,
                                   maxWidth: maxWidth, maxHeight: maxHeight,
                                   tunnelCount: tunnelCount,
                                   timingOverride: timingOverride, colorOverride: colorOverride)
                }
            }
        }
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Choosing the mode to light. The DCP hands the AP its display offerings as
// OSSerialize dictionaries (OSSerialize.swift): PreferredTimingElements and
// TimingElements (resolutions), each timing carrying ColorModes, plus a
// global ColorElements list. This picks one timing and one colour to feed
// `set_digital_out_mode` (A413, {color_id, timing_id}).
//
// Timing, color-format, and HDMI mode selection for DCPAV.
// (:4349-4520). The rules are the ones that lit the M6's HDMI on 2026-10-06
// and the LG 5K over Thunderbolt — their quirks (why colour 3 and not 117,
// why "later ties win") are recorded there and in the comments below. Pure,
// so the host tests pin the choice against built blobs.

struct HDMIMode: Equatable {
    var timing: UInt32 = 0
    var color: UInt32 = 0
    var width: UInt32 = 0
    var height: UInt32 = 0
    var hz: UInt32 = 0
    var tscore: UInt64 = 0
    var cscore: UInt64 = 0
}

enum DCPAVMode {
    private static let noColor: UInt32 = 0xffff_ffff

    private static func u32(_ v: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: v) }

    /// width, height and refresh of timing `t` (Hz is the 16.16 SyncRate's
    /// whole part).
    private static func timingInfo(_ o: OSSerialize, _ t: Int) -> (w: UInt32, h: UInt32, hz: UInt32) {
        let ha = o.get(t, "HorizontalAttributes")
        let va = o.get(t, "VerticalAttributes")
        return (u32(o.num(ha, "Active")), u32(o.num(va, "Active")), u32(o.num(va, "SyncRate") >> 16))
    }

    /// Best colour of timing `t`, from its own ColorModes. depth 8 +
    /// Colorimetry 1 + limited range first, then a real (non-virtual) entry,
    /// then Score. Returns false when the timing lists no colour.
    private static func pickColor(_ o: OSSerialize, _ t: Int, _ m: inout HDMIMode) -> Bool {
        var best: UInt64 = 0
        var found = false
        var c = o.first(o.get(t, "ColorModes"))
        while c >= 0 {
            var sc = o.num(c, "Score") & ((UInt64(1) << 56) - 1)
            if o.num(c, "Depth") == 8 && o.num(c, "Colorimetry") == 1 && o.num(c, "DynamicRange") == 1 {
                sc |= UInt64(1) << 62
            }
            // A virtual colour is the firmware's offer, not the sink's; real
            // ones rank first (on the 5K the virtual 8-bit entry stayed dark).
            if o.num(c, "IsVirtual") == 0 { sc |= UInt64(1) << 63 }
            if !found || sc > best {
                best = sc
                m.color = u32(o.num(c, "ID"))
                m.cscore = sc
                found = true
            }
            c = o.next(c)
        }
        return found
    }

    /// Pick a mode. `preferred` and `timings` are the PreferredTimingElements
    /// and TimingElements blobs (either may be nil); `colors` the global
    /// ColorElements blob. `maxWidth`/`maxHeight` cap the resolution.
    /// `tunnelCount` > 1 is a Thunderbolt multi-tile sink (the 5K), which
    /// changes the ranking. `timingOverride`/`colorOverride` (>= 0) force a
    /// choice. Returns nil when nothing fits — the caller then falls back to
    /// the firmware's default (1280x720, colour 3).
    static func pick(preferred: UnsafeRawBufferPointer?, timings: UnsafeRawBufferPointer?,
                     colors: UnsafeRawBufferPointer?,
                     maxWidth: UInt32 = .max, maxHeight: UInt32 = .max, tunnelCount: Int = 1,
                     timingOverride: Int = -1, colorOverride: Int = -1) -> HDMIMode? {
        var m = HDMIMode()
        var have = false

        for k in 0..<2 {
            guard let blob = (k == 0 ? preferred : timings), let o = OSSerialize.parse(blob) else { continue }
            var t = o.first(o.root)
            while t >= 0 {
                var cand = HDMIMode()
                cand.timing = u32(o.num(t, "ID"))
                cand.tscore = o.num(t, "Score")
                let info = timingInfo(o, t)
                cand.width = info.w; cand.height = info.h; cand.hz = info.hz
                if !pickColor(o, t, &cand) { cand.color = noColor }

                let virtual = o.num(t, "IsVirtual") != 0
                if virtual || cand.color == noColor || info.w == 0 || info.h == 0
                    || info.w > maxWidth || info.h > maxHeight {
                    t = o.next(t); continue
                }
                if timingOverride >= 0 && cand.timing != UInt32(truncatingIfNeeded: timingOverride) {
                    t = o.next(t); continue
                }

                // Best Score, later entries winning ties (macOS picked 89 over
                // 88 on the MS2109); a preferred entry beats any plain one. A
                // Thunderbolt multi-tile sink has no "preferred" split timing,
                // so there the biggest real resolution wins.
                if tunnelCount > 1 {
                    cand.tscore = (UInt64(info.w) * UInt64(info.h) << 24) | (cand.tscore & 0xff_ffff)
                } else if k == 0 {
                    cand.tscore |= UInt64(1) << 63
                }
                if !have || cand.tscore >= m.tscore { m = cand; have = true }
                t = o.next(t)
            }
            if have && k == 0 && tunnelCount <= 1 { break }
        }

        guard have else { return nil }

        // Colour from the global ColorElements (a timing's own ColorModes may
        // only list the tinted/black entries): lowest ID of 8-bit RGB
        // (PixelEncoding 3), Colorimetry 1, limited range, no DownstreamFormat
        // — the clean colour the PCON passes through (3 on the MS2109; 117 is
        // the same with a DownstreamFormat and tints green, 112 is black).
        if tunnelCount <= 1, let cblob = colors, let o = OSSerialize.parse(cblob) {
            var g = m
            g.cscore = 0
            var t = o.first(o.root)
            while t >= 0 {
                if o.num(t, "Depth") == 8 && o.num(t, "PixelEncoding") == 3
                    && o.num(t, "Colorimetry") == 1 && o.num(t, "DynamicRange") == 1
                    && o.get(t, "DownstreamFormat") < 0 {
                    if g.cscore == 0 || o.num(t, "ID") < UInt64(g.color) {
                        g.cscore = UInt64(1) << 62
                        g.color = u32(o.num(t, "ID"))
                    }
                }
                t = o.next(t)
            }
            if g.cscore != 0 { m = g }
        }

        if colorOverride >= 0 { m.color = UInt32(truncatingIfNeeded: colorOverride) }
        return m
    }
}

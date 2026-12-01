// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The IOMFB swap descriptors — the records that actually put a picture on
// the screen. `swap_start_dcp` (A406) hands back a swap id; `swap_submit_dcp`
// (A407) takes a 0x1d30 buffer describing one surface and the mode to show it
// in. This is pure layout: no hardware, so the host tests pin every offset.
// DCP.swift fills in the live framebuffer DVA and sends it over the link.
//
// IOMFB swap descriptors and submit framing, verified on M6 HDMI:
//   - apple_dcp_swap_surface (:4128) builds one SurfaceContents (0x22c);
//   - the submit builder (:4216) lays the IOMFBSwapRec, the surface, its DVA
//     and the null flags into SWAP_SUBMIT_SIZE (0x1d30).
// The record layout is m1n1's V14_7 IOMFBSwapRec (swap_id @0x98, swap_enabled
// @0x14c). `variant` mirrors the driver's `apple_dcp_iomfb_swap_variant` knob
// (0 is the layout that lit the panel; the bits are the documented fallbacks).

enum IOMFBSwap {
    static let recordSize = 0x6e0           // SWAP_REC_SIZE
    static let surfaceSize = 0x22c          // SWAP_SURF_SIZE
    static let submitSize = 0x1d30          // SWAP_SUBMIT_SIZE

    static let startInputSize = 0x10
    static let startOutputSize = 8
    static let submitOutputSize = 0xc

    /// 'BGRA', little-endian, as the oracle writes it (apple_dcp.c:4135).
    static let formatBGRA: UInt32 = 0x4247_5241

    // Little-endian stores, the same idiom as DCP.swift's put32/put64: the
    // target allows the unaligned accesses these offsets need.
    @inline(__always) private static func put16(_ b: UnsafeMutableRawBufferPointer, _ o: Int, _ v: UInt16) {
        b.storeBytes(of: v.littleEndian, toByteOffset: o, as: UInt16.self)
    }
    @inline(__always) private static func put32(_ b: UnsafeMutableRawBufferPointer, _ o: Int, _ v: UInt32) {
        b.storeBytes(of: v.littleEndian, toByteOffset: o, as: UInt32.self)
    }
    @inline(__always) private static func put64(_ b: UnsafeMutableRawBufferPointer, _ o: Int, _ v: UInt64) {
        b.storeBytes(of: v.littleEndian, toByteOffset: o, as: UInt64.self)
    }

    private static func load32(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt32 {
        o + 4 <= b.count ? UInt32(littleEndian: b.loadUnaligned(fromByteOffset: o, as: UInt32.self)) : 0
    }

    /// One SurfaceContents (0x22c) for a `w`×`h` BGRA surface tagged `id`.
    /// `p` must be at least `surfaceSize`; it is zeroed first.
    static func surface(into p: UnsafeMutableRawBufferPointer, width w: UInt32, height h: UInt32,
                        id: UInt32, variant: UInt32 = 0) {
        guard p.count >= surfaceSize else { return }
        for i in 0..<surfaceSize { p[i] = 0 }
        // is_tiled @0, unk @1/@2, plane_cnt @3, plane_cnt2 @7 all 0.
        put32(p, 0x0b, formatBGRA)              // format 'BGRA'
        p[0x13] = 13                            // xfer_func
        p[0x14] = 1                             // colorspace
        put32(p, 0x15, w &* 4)                  // stride
        put16(p, 0x19, 4)                       // pix_size
        p[0x1b] = 1                             // pel_w
        p[0x1c] = 1                             // pel_h
        put32(p, 0x21, w)                       // width
        put32(p, 0x25, h)                       // height
        put32(p, 0x29, w &* h &* 4)             // buf_size
        put32(p, 0x35, id)                      // surface_id (== surf_ids[0])
        put64(p, 0x51, 1)                       // has_comp
        put64(p, 0x149, 1)                      // has_planes
        // has_compr_info @0x1ed stays 0.
        if variant & 1 != 0 {
            put32(p, 0x1f5, 1); put32(p, 0x1f9, 1); put32(p, 0x1fd, 0xffff_ffff)
        }
        if variant & 2 != 0 {
            let pl = 0x59                        // planes[0], PlaneInfo 0x50
            put32(p, 0x03, 1)                    // plane_cnt
            put32(p, 0x07, 1)                    // plane_cnt2
            put32(p, pl + 0x00, w)
            put32(p, pl + 0x04, h)
            put32(p, pl + 0x10, w &* 4)          // stride
            put32(p, pl + 0x14, w &* 4 &* h)     // size
            put16(p, pl + 0x18, 4)               // tile_size
            p[pl + 0x1a] = 1                     // tile_w
            p[pl + 0x1b] = 1                     // tile_h
            p[pl + 0x28] = 1
        }
        if variant & 4 != 0 {
            p[0x14] = 0; p[0x1b] = 0; p[0x1c] = 0
        }
    }

    /// Build the A407 swap_submit buffer for one BGRA surface. `b` must be at
    /// least `submitSize`; it is zeroed first. `surfaceDVA` is the
    /// framebuffer's device address in dart-disp0, `swapID` the value the DCP
    /// returned from swap_start. `src` is the surface's own size, `dst` the
    /// mode it is shown in — equal for a full-screen surface.
    @discardableResult
    static func submit(into b: UnsafeMutableRawBufferPointer, swapID: UInt32, surfaceDVA: UInt64,
                       srcWidth sw: UInt32, srcHeight sh: UInt32,
                       width w: UInt32, height h: UInt32, variant: UInt32 = 0) -> Bool {
        guard b.count >= submitSize else { return false }
        for i in 0..<submitSize { b[i] = 0 }
        // IOMFBSwapRec.
        put64(b, 0x40, 0x0086_1202)             // flags1
        put64(b, 0x48, 0x4)                     // flags2
        put32(b, 0x98, swapID)
        put32(b, 0x9c, 3)                       // surf_ids[0]
        put32(b, 0xac + 8, sw)                  // src_rect[0] = {0, 0, sw, sh}
        put32(b, 0xac + 12, sh)
        put32(b, 0xec, 1)                       // surf_flags[0]
        put32(b, 0x10c + 8, w)                  // dst_rect[0] = {0, 0, w, h}
        put32(b, 0x10c + 12, h)
        put32(b, 0x14c, 0x8000_0001)            // swap_enabled: layer 0 + bit31
        put32(b, 0x150, 0x8000_0001)            // swap_completed
        if variant & 8 != 0 { b[0x350] = 1 }
        if variant & 16 != 0 { put32(b, 0x1d1a, 1) }
        // surf[0] and its address in dart-disp0.
        surface(into: UnsafeMutableRawBufferPointer(rebasing: b[recordSize..<recordSize + surfaceSize]),
                width: sw, height: sh, id: 3, variant: variant)
        put64(b, 0xf90, surfaceDVA)
        // null flags: swap_rec and surf[0] present, the rest absent.
        b[0x1d22] = 0
        b[0x1d23] = 0
        for i in 1..<4 { b[0x1d23 + i] = 1 }    // surf[1..3]
        for i in 0..<6 { b[0x1d27 + i] = 1 }    // surf2[0..5]
        return true
    }

    /// The swap id the DCP returned in swap_start's 8-byte output (le32 @0).
    static func startSwapID(_ out: UnsafeRawBufferPointer) -> UInt32 { load32(out, 0) }
    /// swap_start's status word (le32 @4).
    static func startStatus(_ out: UnsafeRawBufferPointer) -> UInt32 { load32(out, 4) }

    /// swap_submit's IOMFBStatus — read from out+5, NOT out+0. The firmware
    /// stub stores it with `stur w0,[out,#5]` (apple_dcp.c:4251); reading
    /// out+0 gets the bool and misreports every swap as succeeding.
    static func submitStatus(_ out: UnsafeRawBufferPointer) -> UInt32 { load32(out, 5) }
}

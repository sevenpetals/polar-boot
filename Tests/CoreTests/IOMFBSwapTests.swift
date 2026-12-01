// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// Pins the IOMFB swap descriptors and submit framing. A
/// wrong offset here is a swap the firmware rejects or a green screen, with
/// no way to see it but on the machine — so every field the driver writes is
/// checked here instead.
final class IOMFBSwapTests: XCTestCase {
    private func read32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }
    private func read16(_ b: [UInt8], _ o: Int) -> UInt16 {
        UInt16(b[o]) | UInt16(b[o + 1]) << 8
    }
    private func read64(_ b: [UInt8], _ o: Int) -> UInt64 {
        UInt64(read32(b, o)) | UInt64(read32(b, o + 4)) << 32
    }

    func testSizes() {
        XCTAssertEqual(IOMFBSwap.recordSize, 0x6e0)
        XCTAssertEqual(IOMFBSwap.surfaceSize, 0x22c)
        XCTAssertEqual(IOMFBSwap.submitSize, 0x1d30)
    }

    /// A full-screen 1280×720 BGRA surface at a known DVA, variant 0 — the
    /// exact shape that lit the M6 (modeset 3/89, 1280x720).
    func testSubmitRecordAndSurface() {
        var b = [UInt8](repeating: 0xaa, count: IOMFBSwap.submitSize)
        let dva: UInt64 = 0x4_1234_0000
        let ok = b.withUnsafeMutableBytes {
            IOMFBSwap.submit(into: $0, swapID: 0x55, surfaceDVA: dva,
                             srcWidth: 1280, srcHeight: 720, width: 1280, height: 720)
        }
        XCTAssertTrue(ok)

        // IOMFBSwapRec.
        XCTAssertEqual(read64(b, 0x40), 0x0086_1202)        // flags1
        XCTAssertEqual(read64(b, 0x48), 0x4)                // flags2
        XCTAssertEqual(read32(b, 0x98), 0x55)               // swap_id
        XCTAssertEqual(read32(b, 0x9c), 3)                  // surf_ids[0]
        XCTAssertEqual(read32(b, 0xac + 8), 1280)           // src_rect w
        XCTAssertEqual(read32(b, 0xac + 12), 720)           // src_rect h
        XCTAssertEqual(read32(b, 0xac + 0), 0)              // src_rect x
        XCTAssertEqual(read32(b, 0xac + 4), 0)              // src_rect y
        XCTAssertEqual(read32(b, 0xec), 1)                  // surf_flags[0]
        XCTAssertEqual(read32(b, 0x10c + 8), 1280)          // dst_rect w
        XCTAssertEqual(read32(b, 0x10c + 12), 720)          // dst_rect h
        XCTAssertEqual(read32(b, 0x14c), 0x8000_0001)       // swap_enabled
        XCTAssertEqual(read32(b, 0x150), 0x8000_0001)       // swap_completed
        XCTAssertEqual(b[0x350], 0)                         // variant&8 not set

        // Surface, at record_size.
        let s = IOMFBSwap.recordSize
        XCTAssertEqual(read32(b, s + 0x0b), 0x4247_5241)    // 'BGRA'
        XCTAssertEqual(b[s + 0x13], 13)                     // xfer_func
        XCTAssertEqual(b[s + 0x14], 1)                      // colorspace
        XCTAssertEqual(read32(b, s + 0x15), 1280 * 4)       // stride
        XCTAssertEqual(read16(b, s + 0x19), 4)              // pix_size
        XCTAssertEqual(b[s + 0x1b], 1)                      // pel_w
        XCTAssertEqual(b[s + 0x1c], 1)                      // pel_h
        XCTAssertEqual(read32(b, s + 0x21), 1280)           // width
        XCTAssertEqual(read32(b, s + 0x25), 720)            // height
        XCTAssertEqual(read32(b, s + 0x29), 1280 * 720 * 4) // buf_size
        XCTAssertEqual(read32(b, s + 0x35), 3)              // surface_id == surf_ids[0]
        XCTAssertEqual(read64(b, s + 0x51), 1)              // has_comp
        XCTAssertEqual(read64(b, s + 0x149), 1)             // has_planes
        XCTAssertEqual(read64(b, s + 0x1ed), 0)             // has_compr_info

        // Surface DVA and null flags.
        XCTAssertEqual(read64(b, 0xf90), dva)
        XCTAssertEqual(b[0x1d22], 0)                        // swap_rec present
        XCTAssertEqual(b[0x1d23], 0)                        // surf[0] present
        XCTAssertEqual(b[0x1d24], 1)                        // surf[1..3] absent
        XCTAssertEqual(b[0x1d25], 1)
        XCTAssertEqual(b[0x1d26], 1)
        for i in 0..<6 { XCTAssertEqual(b[0x1d27 + i], 1) } // surf2[0..5] absent

        // The zeroed buffer really was zeroed where nothing writes (0xaa gone).
        XCTAssertEqual(read32(b, 0x100), 0)
    }

    /// Scaling a smaller surface into a bigger mode: src is the surface,
    /// dst the mode (apple_dcp.c:4222-4226).
    func testSubmitScaled() {
        var b = [UInt8](repeating: 0, count: IOMFBSwap.submitSize)
        b.withUnsafeMutableBytes {
            _ = IOMFBSwap.submit(into: $0, swapID: 1, surfaceDVA: 0,
                                 srcWidth: 640, srcHeight: 480, width: 1920, height: 1080)
        }
        XCTAssertEqual(read32(b, 0xac + 8), 640)            // src w
        XCTAssertEqual(read32(b, 0xac + 12), 480)           // src h
        XCTAssertEqual(read32(b, 0x10c + 8), 1920)          // dst w
        XCTAssertEqual(read32(b, 0x10c + 12), 1080)         // dst h
        let s = IOMFBSwap.recordSize
        XCTAssertEqual(read32(b, s + 0x21), 640)            // surface is the source size
        XCTAssertEqual(read32(b, s + 0x25), 480)
    }

    /// variant knobs match the documented fallbacks (apple_dcp.c:4146-4172).
    func testVariantBits() {
        var b = [UInt8](repeating: 0, count: IOMFBSwap.submitSize)
        b.withUnsafeMutableBytes {
            _ = IOMFBSwap.submit(into: $0, swapID: 0, surfaceDVA: 0,
                                 srcWidth: 800, srcHeight: 600, width: 800, height: 600,
                                 variant: 8 | 1 | 2)
        }
        XCTAssertEqual(b[0x350], 1)                         // variant&8
        let s = IOMFBSwap.recordSize
        XCTAssertEqual(read32(b, s + 0x1f5), 1)             // variant&1
        XCTAssertEqual(read32(b, s + 0x1f9), 1)
        XCTAssertEqual(read32(b, s + 0x1fd), 0xffff_ffff)
        XCTAssertEqual(read32(b, s + 0x03), 1)              // variant&2 plane_cnt
        XCTAssertEqual(read32(b, s + 0x07), 1)
        XCTAssertEqual(read32(b, s + 0x59 + 0x10), 800 * 4) // plane stride
    }

    func testTooSmallBufferRefused() {
        var b = [UInt8](repeating: 0, count: IOMFBSwap.submitSize - 1)
        let ok = b.withUnsafeMutableBytes {
            IOMFBSwap.submit(into: $0, swapID: 0, surfaceDVA: 0,
                             srcWidth: 1, srcHeight: 1, width: 1, height: 1)
        }
        XCTAssertFalse(ok)
    }

    /// swap_start gives the id at out+0, status at out+4; swap_submit's
    /// status is at out+5, not out+0 (the one gotcha the oracle flags).
    func testOutputReaders() {
        var start = [UInt8](repeating: 0, count: IOMFBSwap.startOutputSize)
        start[0] = 0x42; start[1] = 0; start[2] = 0; start[3] = 0
        start[4] = 0x01; start[5] = 0; start[6] = 0; start[7] = 0
        start.withUnsafeBytes {
            XCTAssertEqual(IOMFBSwap.startSwapID($0), 0x42)
            XCTAssertEqual(IOMFBSwap.startStatus($0), 1)
        }

        var out = [UInt8](repeating: 0, count: IOMFBSwap.submitOutputSize)
        out[0] = 1                                          // bool — must be ignored
        out[1] = 0; out[2] = 0; out[3] = 0; out[4] = 0      // u32 @1
        out[5] = 0x34; out[6] = 0x12; out[7] = 0; out[8] = 0 // IOMFBStatus @5
        out.withUnsafeBytes {
            XCTAssertEqual(IOMFBSwap.submitStatus($0), 0x1234)
        }
    }
}

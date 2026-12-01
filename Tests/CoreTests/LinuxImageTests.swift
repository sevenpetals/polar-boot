// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class LinuxImageTests: XCTestCase {
    /// Header bytes of Debian's 6.1 arm64 Image (first 0x40 bytes).
    private func makeImageHeader(magic: UInt32 = 0x644d_5241) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 0x40)
        func put(_ v: UInt64, at o: Int) { for i in 0..<8 { b[o + i] = UInt8((v >> (8 * UInt64(i))) & 0xff) } }
        b[0] = 0x4d; b[1] = 0x5a                          // "MZ"
        put(0x0, at: 0x08)                                 // text_offset
        put(0x0201_0000, at: 0x10)                         // image_size
        put(0x0a, at: 0x18)                                // flags: LE, 4K, relocatable
        for i in 0..<4 { b[0x38 + i] = UInt8((magic >> (8 * UInt32(i))) & 0xff) }
        return b
    }

    func testParsesHeader() {
        let bytes = makeImageHeader()
        bytes.withUnsafeBufferPointer { buf in
            let pa = PhysicalAddress(UInt64(UInt(bitPattern: buf.baseAddress!)))
            guard let h = LinuxImageHeader(at: pa) else { return XCTFail("no header") }
            XCTAssertEqual(h.textOffset, 0)
            XCTAssertEqual(h.imageSize, 0x0201_0000)
            XCTAssertEqual(h.flags, 0x0a)
            XCTAssertFalse(h.isBigEndian)
            XCTAssertEqual(h.pageSizeCode, 1)
            XCTAssertTrue(h.isRelocatable)
            XCTAssertEqual(h.entry, pa)
            XCTAssertEqual(h.end.raw, pa.raw + 0x0201_0000)
        }
    }

    func testRejectsBadMagic() {
        let bytes = makeImageHeader(magic: 0x1234_5678)
        bytes.withUnsafeBufferPointer { buf in
            XCTAssertNil(LinuxImageHeader(at: PhysicalAddress(UInt64(UInt(bitPattern: buf.baseAddress!)))))
        }
    }

    func testFDTHeaderIsBigEndian() {
        var b = [UInt8](repeating: 0, count: 0x28)
        b[0] = 0xd0; b[1] = 0x0d; b[2] = 0xfe; b[3] = 0xed          // magic, BE
        b[4] = 0x00; b[5] = 0x10; b[6] = 0x00; b[7] = 0x00          // totalsize = 0x100000
        b.withUnsafeBufferPointer { buf in
            let pa = PhysicalAddress(UInt64(UInt(bitPattern: buf.baseAddress!)))
            guard let fdt = DeviceTreeBlob(at: pa) else { return XCTFail("no fdt") }
            XCTAssertEqual(fdt.totalSize, 0x10_0000)
        }
        b[0] = 0xed; b[3] = 0xd0                                     // little-endian magic must be rejected
        b.withUnsafeBufferPointer { buf in
            XCTAssertNil(DeviceTreeBlob(at: PhysicalAddress(UInt64(UInt(bitPattern: buf.baseAddress!)))))
        }
    }
}

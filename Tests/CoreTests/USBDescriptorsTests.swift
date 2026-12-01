// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// Every byte the gadget tells a host, so a change to the descriptors is a
/// change to this file too.
final class USBDescriptorsTests: XCTestCase {
    private func descriptor(_ type: UInt8, _ index: UInt8 = 0, serial: String = "C02TEST00001",
                            capacity: Int = 256) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: capacity)
        let s = Array(serial.utf8)
        let n = s.withUnsafeBufferPointer { sp in
            out.withUnsafeMutableBufferPointer { op in
                USBDescriptors.descriptor(type: type, index: index, serial: sp, into: op)
            }
        }
        return n.map { Array(out[0..<$0]) }
    }

    func testDevice() {
        XCTAssertEqual(descriptor(1), [
            0x12, 0x01, 0x00, 0x02, 0xef, 0x02, 0x01, 0x40,
            0x09, 0x12, 0x01, 0x00, 0x00, 0x01, 0x01, 0x02, 0x03, 0x01,
        ])
    }

    func testQualifier() {
        XCTAssertEqual(descriptor(6), [0x0a, 0x06, 0x00, 0x02, 0xef, 0x02, 0x01, 0x40, 0x00, 0x00])
    }

    func testConfiguration() {
        let expected: [UInt8] = [
            0x09, 0x02, 0x4b, 0x00, 0x02, 0x01, 0x00, 0xc0, 0x32,
            0x08, 0x0b, 0x00, 0x02, 0x02, 0x02, 0x00, 0x00,           // IAD
            0x09, 0x04, 0x00, 0x00, 0x01, 0x02, 0x02, 0x00, 0x00,     // IF0 ACM
            0x05, 0x24, 0x00, 0x10, 0x01,                             // Header
            0x05, 0x24, 0x01, 0x00, 0x01,                             // Call Management
            0x04, 0x24, 0x02, 0x02,                                   // ACM
            0x05, 0x24, 0x06, 0x00, 0x01,                             // Union
            0x07, 0x05, 0x81, 0x03, 0x40, 0x00, 0x0a,                 // notify
            0x09, 0x04, 0x01, 0x00, 0x02, 0x0a, 0x00, 0x00, 0x00,     // IF1 data
            0x07, 0x05, 0x02, 0x02, 0x00, 0x02, 0x00,                 // bulk OUT
            0x07, 0x05, 0x82, 0x02, 0x00, 0x02, 0x00,                 // bulk IN
        ]
        XCTAssertEqual(expected.count, USBDescriptors.configurationLength)
        XCTAssertEqual(descriptor(2), expected)
        XCTAssertNil(descriptor(2, 1))
    }

    func testStrings() {
        XCTAssertEqual(descriptor(3, 0), [0x04, 0x03, 0x09, 0x04])
        let manufacturer = descriptor(3, 1)!
        XCTAssertEqual(manufacturer[0], 2 + 2 * 10)
        XCTAssertEqual(manufacturer[1], 3)
        XCTAssertEqual(Array(manufacturer[2..<6]), [0x70, 0x00, 0x6f, 0x00])   // "po"
        XCTAssertNil(descriptor(3, 4))
    }

    /// Not m1n1's serial: macOS names the tty after it, and the rig tells
    /// m1n1's proxy port apart by that name.
    func testSerialIsPrefixed() {
        let s = descriptor(3, 3)!
        XCTAssertEqual(Int(s[0]), 2 + 2 * 14)
        let text = stride(from: 2, to: s.count, by: 2).map { Character(UnicodeScalar(s[$0])) }
        XCTAssertEqual(String(text), "PBC02TEST00001")
        let empty = descriptor(3, 3, serial: "")!
        XCTAssertEqual(String(stride(from: 2, to: empty.count, by: 2).map { Character(UnicodeScalar(empty[$0])) }),
                       "PB-0")
        let odd = descriptor(3, 3, serial: "A-b c\u{1}9")!
        XCTAssertEqual(String(stride(from: 2, to: odd.count, by: 2).map { Character(UnicodeScalar(odd[$0])) }),
                       "PBAbc9")
    }

    func testOverflowIsNilNotAFault() {
        XCTAssertNil(descriptor(2, capacity: 16))
    }

    func testUnknownTypeIsNil() {
        XCTAssertNil(descriptor(0x0f))
    }
}

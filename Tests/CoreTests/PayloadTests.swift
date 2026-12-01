// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
import Foundation
@testable import PolarBootCore

/// The appended-payload format, against blobs assembled the way m1n1's own
/// README says to assemble one: by concatenation.
///
/// The oracle here is `src/payload.c` rather than a fixture — the format has no
/// header to check against, so what is asserted is the behaviour that file
/// documents, including the three places where it stops early. Those are the
/// cases worth having tests for; a well-formed blob parsing is the easy half.
final class PayloadTests: XCTestCase {

    // MARK: - building blobs

    /// A minimal flattened device tree: only the header matters here, because
    /// `fdt_totalsize` is the only field the scanner reads.
    private func fdt(totalSize: Int) -> [UInt8] {
        var b: [UInt8] = [0xd0, 0x0d, 0xfe, 0xed]
        b += withUnsafeBytes(of: UInt32(totalSize).bigEndian) { Array($0) }
        b += [UInt8](repeating: 0xab, count: totalSize - 8)
        return b
    }

    /// An AArch64 `Image`: the magic lives at 0x38, not at the start.
    private func kernel(size: Int) -> [UInt8] {
        var b = [UInt8](repeating: 0x5a, count: size)
        b[0x38] = 0x41; b[0x39] = 0x52; b[0x3a] = 0x4d; b[0x3b] = 0x64   // "ARM\x64"
        return b
    }

    private func variable(_ s: String) -> [UInt8] { Array((s + "\n").utf8) }

    /// The terminator, and also what `Tools/padimage.py` leaves behind.
    private let terminator: [UInt8] = [0, 0, 0, 0]

    private enum Kind: String { case variable, deviceTree, kernel, initramfs }

    /// What an item was, and a *copy* of its bytes.
    ///
    /// The copy is the point. A `Payload` carries an `UnsafeRawBufferPointer`
    /// into the region it was parsed from, and here that region is the closure
    /// argument of `withUnsafeBytes` — valid only until the closure returns. So
    /// the bytes are taken while it is still alive; holding the pointer instead
    /// reads freed stack, which mostly still looks right and occasionally does
    /// not.
    private struct Item {
        let kind: Kind
        let bytes: [UInt8]
        var text: String { String(decoding: bytes, as: UTF8.self) }
        var count: Int { bytes.count }
    }

    private func scan(_ bytes: [UInt8]) -> (items: [Item], end: PayloadEnd) {
        var items: [Item] = []
        var end: PayloadEnd = .end
        bytes.withUnsafeBytes { region in
            end = PayloadScan.walk(region) { payload in
                switch payload {
                case .variable(let r):   items.append(Item(kind: .variable, bytes: Array(r)))
                case .deviceTree(let r): items.append(Item(kind: .deviceTree, bytes: Array(r)))
                case .kernel(let r):     items.append(Item(kind: .kernel, bytes: Array(r)))
                case .initramfs(let r):  items.append(Item(kind: .initramfs, bytes: Array(r)))
                }
            }
        }
        return (items, end)
    }

    // MARK: - the shape a real boot.bin has

    func testVariablesThenTreesThenKernel() {
        let tree = fdt(totalSize: 64)
        let blob = variable("chainload=b5289046;m1n1/boot.bin")
            + variable("chosen.asahi,efi-system-partition=b5289046")
            + tree + tree
            + kernel(size: 256)
        let (items, end) = scan(blob)

        XCTAssertEqual(items.map(\.kind.rawValue),
                       ["variable", "variable", "deviceTree", "deviceTree", "kernel"])
        XCTAssertEqual(items[0].text, "chainload=b5289046;m1n1/boot.bin")
        XCTAssertEqual(items[1].text, "chosen.asahi,efi-system-partition=b5289046")
        // Self-delimiting, which is what lets a second tree follow the first.
        XCTAssertEqual(items[2].count, 64)
        XCTAssertEqual(items[3].count, 64)
        XCTAssertEqual(items[4].count, 256)
        // A kernel is the end of the road, not an item like any other.
        guard case .kernel = end else { return XCTFail("\(end)") }
    }

    /// The trap that decides the layout: `load_kernel` is handed size 0 for an
    /// in-line payload and returns NULL, so the scan *ends* at a kernel. A
    /// variable placed after one is not "ignored" — it is never looked at.
    func testAnythingAfterAKernelIsUnreachable() {
        let blob = kernel(size: 128) + variable("chainload=nope") + terminator
        let (items, end) = scan(blob)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].kind, .kernel)
        guard case .kernel = end else { return XCTFail("\(end)") }
        // And the kernel swallowed the rest, because it has no length of its own.
        XCTAssertEqual(items[0].count, blob.count)
    }

    /// `padimage.py` zero-fills to image_size, so an image with nothing appended
    /// terminates correctly without anyone writing a terminator.
    func testZeroFillIsTheTerminator() {
        let (items, end) = scan([UInt8](repeating: 0, count: 4096))
        XCTAssertTrue(items.isEmpty)
        guard case .end = end else { return XCTFail("\(end)") }
    }

    func testEmptyAndShortRegionsEndCleanly() {
        for count in 0..<4 {
            let (items, end) = scan([UInt8](repeating: 0x41, count: count))
            XCTAssertTrue(items.isEmpty, "\(count)")
            guard case .end = end else { return XCTFail("\(count): \(end)") }
        }
    }

    // MARK: - where it stops, and says so

    func testUnknownMagicStopsAndReportsWhere() {
        let tree = fdt(totalSize: 32)
        let blob = tree + [0xde, 0xad, 0xbe, 0xef] + tree
        let (items, end) = scan(blob)
        XCTAssertEqual(items.count, 1)          // the second tree is unreachable
        guard case .unknown(let at) = end else { return XCTFail("\(end)") }
        XCTAssertEqual(at, 32)
    }

    func testCompressedIsRefusedRatherThanSkipped() {
        for magic: [UInt8] in [[0x1f, 0x8b, 0x08, 0x00],
                               [0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00]] {
            let (items, end) = scan(magic + [UInt8](repeating: 0x11, count: 64))
            XCTAssertTrue(items.isEmpty)
            guard case .compressed = end else { return XCTFail("\(end)") }
        }
    }

    /// A tree whose length runs past the end of what we were given. m1n1 would
    /// read off the end of the buffer; we stop. This is the case that matters
    /// once the bytes come off an ESP rather than out of our own image.
    func testTreeLongerThanTheRegionIsTruncated() {
        let mostOfATree = Array(fdt(totalSize: 256).prefix(128))
        let (items, end) = scan(mostOfATree)
        XCTAssertTrue(items.isEmpty)
        guard case .truncated(let at) = end else { return XCTFail("\(end)") }
        XCTAssertEqual(at, 0)
    }

    /// SEPFW, which m1n1 appends after itself. Its IMG4 container starts five
    /// bytes in, and finding it means the payloads are over.
    func testIMG4EndsTheScan() {
        let blob = variable("tso=1")
            + [0x30, 0x82, 0x01, 0x02, 0x03, 0x16, 0x04, 0x49, 0x4d, 0x47, 0x34]
            + [UInt8](repeating: 0x77, count: 32)
        let (items, end) = scan(blob)
        XCTAssertEqual(items.count, 1)
        guard case .end = end else { return XCTFail("\(end)") }
    }

    // MARK: - variables, and what is not one

    func testVariableBoundsStopARunawayParse() {
        // An `=` further into the name than m1n1 looks is not a variable.
        let longName = String(repeating: "a", count: 200) + "=x"
        let (items, end) = scan(variable(longName))
        XCTAssertTrue(items.isEmpty)
        guard case .unknown = end else { return XCTFail("\(end)") }

        // A value with no newline inside the limit is not one either: without
        // this, one stray `=` in a blob swallows everything after it.
        var noNewline = Array("k=".utf8)
        noNewline += [UInt8](repeating: 0x41, count: 4096)
        let (items2, end2) = scan(noNewline)
        XCTAssertTrue(items2.isEmpty)
        guard case .unknown = end2 else { return XCTFail("\(end2)") }
    }

    func testVariableAtTheLimitsIsStillAVariable() {
        let name = String(repeating: "n", count: PayloadScan.maxVariableName - 1)
        let value = String(repeating: "v", count: PayloadScan.maxVariableValue)
        let (items, _) = scan(variable("\(name)=\(value)") + terminator)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].kind, .variable)
        XCTAssertEqual(items[0].text, "\(name)=\(value)")
    }

    func testEmptyValueIsAVariable() {
        let (items, _) = scan(variable("display=") + terminator)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].kind, .variable)
        XCTAssertEqual(items[0].text, "display=")
    }

    // MARK: - the m1n1-specific wrappers

    func testSignatureBlockIsSkippedByItsOwnLength() {
        var sig = Array("m1n1_sig".utf8)
        sig += withUnsafeBytes(of: UInt32(32).littleEndian) { Array($0) }
        sig += [UInt8](repeating: 0xcc, count: 20)          // 8 + 4 + 20 = 32
        let (items, end) = scan(sig + fdt(totalSize: 16) + terminator)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].kind, .deviceTree)
        XCTAssertEqual(items[0].count, 16)
        guard case .end = end else { return XCTFail("\(end)") }
    }

    func testInitramfsCarriesItsLengthSoSomethingCanFollow() {
        var ir = Array("m1n1_initramfs".utf8)
        ir += withUnsafeBytes(of: UInt32(24).littleEndian) { Array($0) }
        ir += [UInt8](repeating: 0x07, count: 24)
        let (items, end) = scan(ir + fdt(totalSize: 16) + terminator)
        XCTAssertEqual(items.map(\.kind.rawValue), ["initramfs", "deviceTree"])
        XCTAssertEqual(items[0].count, 24)
        guard case .end = end else { return XCTFail("\(end)") }
    }

    /// A bare cpio has no length either, so like a kernel it runs to the end.
    func testBareCpioRunsToTheEnd() {
        let blob = Array("070701".utf8) + [UInt8](repeating: 0x31, count: 64)
        let (items, end) = scan(blob)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].kind, .initramfs)
        XCTAssertEqual(items[0].count, blob.count)
        guard case .end = end else { return XCTFail("\(end)") }
    }
}

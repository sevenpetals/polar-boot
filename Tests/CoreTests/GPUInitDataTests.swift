// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
import Foundation
@testable import PolarBootCore

/// The GPU init data, against m1n1's own.
///
/// There is no golden copy of these buffers anywhere in m1n1 — no fixture, no
/// test, no dump tool — so the only authoritative version is the one this
/// machine built, which `capture_fixtures.py` reads back out of the addresses
/// m1n1's own prepared tree names. This compares ours to those, byte for byte.
///
/// The count of differing bytes is a ratchet, like `differ` in the conformance
/// test: it may come down and never up. Naming the fields behind a difference
/// is `Tools/gpu_initdata_layout.py --text`, which prints m1n1's value for every
/// field it wrote.
final class GPUInitDataTests: XCTestCase {
    /// Bytes still unlike m1n1's, per buffer. They may come down, never up.
    static let hwDataARatchet = 0
    static let hwDataBRatchet = 0
    static let globalsRatchet = 0

    /// A machine's answers, replayed from `facts.txt`. The GPU's three identity
    /// registers are all this needs — but an *unrecorded* address has to be a
    /// failure rather than a nil, or a fixture set that predates the recording
    /// would quietly test nothing.
    private final class Registers: MachineEnvironment {
        private let values: [UInt64: UInt32]
        private(set) var missed: [UInt64] = []
        init(_ values: [UInt64: UInt32]) { self.values = values }
        func register32(at address: UInt64) -> UInt32? {
            guard let v = values[address] else { missed.append(address); return nil }
            return v
        }
        func iommuAddress(iommu: UInt64, stream: Int, paddr: UInt64, size: UInt64) -> UInt64? { nil }
        func bytes(at address: UInt64, count: Int) -> UnsafeBufferPointer<UInt8>? { nil }
        func writableMemory(at address: UInt64, count: Int) -> UnsafeMutableRawPointer? { nil }
        /// A recording is a block that was powered when it was taken.
        func powerOn(_ device: StaticString) -> Bool { true }
        func note(_ message: StaticString) {}
        func warn(_ message: StaticString) {}
    }

    private struct Fixture {
        let adt: [UInt8]
        let environment: Registers
        let hwDataA: [UInt8]
        let hwDataB: [UInt8]
        let globals: [UInt8]
    }

    private func load() throws -> Fixture {
        guard let dir = ProcessInfo.processInfo.environment["POLAR_FIXTURES"] else {
            throw XCTSkip("set POLAR_FIXTURES to a directory from Tools/capture_fixtures.py")
        }
        let root = URL(fileURLWithPath: NSString(string: dir).expandingTildeInPath)
        func read(_ name: String) throws -> [UInt8] {
            [UInt8](try Data(contentsOf: root.appendingPathComponent(name)))
        }
        let facts = try String(contentsOf: root.appendingPathComponent("facts.txt"),
                               encoding: .utf8)
        var registers: [UInt64: UInt32] = [:]
        for line in facts.split(separator: "\n") {
            let w = line.split(separator: " ").map(String.init)
            guard w.count == 3, w[0] == "register",
                  let a = UInt64(w[1].dropFirst(2), radix: 16),
                  let v = UInt32(w[2].dropFirst(2), radix: 16) else { continue }
            registers[a] = v
        }
        return Fixture(adt: try read("adt.bin"), environment: Registers(registers),
                       hwDataA: try read("gpu-hw-cal-a.bin"),
                       hwDataB: try read("gpu-hw-cal-b.bin"),
                       globals: try read("gpu-globals.bin"))
    }

    private func withADT(_ bytes: [UInt8], _ body: (ADT) -> Void) {
        bytes.withUnsafeBufferPointer { buffer in
            guard let adt = ADT(at: UInt64(UInt(bitPattern: buffer.baseAddress!)),
                                size: buffer.count) else {
                return XCTFail("the fixture's adt.bin does not parse")
            }
            body(adt)
        }
    }

    /// Fill a buffer the size of the layout and say which bytes disagree.
    private func compare(_ ours: [UInt8], _ theirs: [UInt8], _ label: String) -> Int {
        var differing = 0
        var firstFew: [String] = []
        for i in 0..<ours.count where ours[i] != theirs[i] {
            differing += 1
            if firstFew.count < 12 {
                firstFew.append(String(format: "%05x: ours %02x theirs %02x", i, ours[i], theirs[i]))
            }
        }
        if differing > 0 {
            print("\n=== \(label): \(differing) of \(ours.count) bytes differ ===")
            for line in firstFew { print("  " + line) }
            print("  (Tools/gpu_initdata_layout.py --text names the field at an offset)")
        }
        return differing
    }

    /// What this machine answers, which is what the fill is built from.
    func testThePowerConfigIsThisMachines() throws {
        let fixture = try load()
        withADT(fixture.adt) { adt in
            guard let power = GPUPowerConfig.read(adt, environment: fixture.environment) else {
                return XCTFail("no power config; unanswered registers: \(fixture.environment.missed)")
            }
            XCTAssertEqual(power.stateCount, 7)
            XCTAssertEqual(power.basePState, 1)
            XCTAssertEqual(power.maxPState, 6)
            XCTAssertEqual(power.maxPowerMilliwatts, 19278)
            XCTAssertEqual(power.maxFrequencyMHz, 1278)
            XCTAssertEqual(power.coreCount, 8)
            XCTAssertEqual(power.gpuRevision, 4)          // B1
            XCTAssertEqual(power.uatTTBBase, 0x9_fffb_8000)
            XCTAssertEqual(power.voltage(state: 6, cluster: 0), 918)
            XCTAssertEqual(power.frequencyHz[6], 1_278_000_000)
            // Every core fused on, so the leakage is the unscaled figure —
            // which is the one case where our soft float and m1n1's hardware
            // float have to agree exactly, and do.
            XCTAssertEqual(power.coreLeak[0].bits, Float(1000.0).bitPattern)
            XCTAssertEqual(power.sramLeak[0].bits, Float(45.0).bitPattern)
        }
    }

    /// The acceptance test: our `hw-cal-a` against the one this machine built.
    func testHWDataAMatchesWhatThisMachineBuilt() throws {
        let fixture = try load()
        let size = HWDataALayout.size
        XCTAssertGreaterThanOrEqual(fixture.hwDataA.count, size)
        var ours = [UInt8](repeating: 0, count: size)
        withADT(fixture.adt) { adt in
            guard let power = GPUPowerConfig.read(adt, environment: fixture.environment) else {
                return XCTFail("no power config")
            }
            ours.withUnsafeMutableBytes { raw in
                GPUInitData.fillHWDataA(GPUBuffer(raw.baseAddress!, size: size), power: power)
            }
        }
        let theirs = Array(fixture.hwDataA[0..<size])
        // A buffer we forgot to fill would compare equal to nothing and still
        // need saying so: m1n1 left 452 bytes non-zero in this one.
        XCTAssertEqual(ours.filter { $0 != 0 }.count, theirs.filter { $0 != 0 }.count,
                       "the fill wrote a different number of non-zero bytes")
        XCTAssertEqual(theirs.filter { $0 != 0 }.count, 452)
        let differing = compare(ours, theirs, "hw-cal-a")
        XCTAssertLessThanOrEqual(differing, Self.hwDataARatchet,
                                 "more bytes differ than the ratchet allows")
        if differing < Self.hwDataARatchet {
            XCTFail("\(differing) differ, ratchet is \(Self.hwDataARatchet) — lower it")
        }
    }

    func testHWDataBMatchesWhatThisMachineBuilt() throws {
        let fixture = try load()
        let size = HWDataBLayout.size
        var ours = [UInt8](repeating: 0, count: size)
        withADT(fixture.adt) { adt in
            guard let power = GPUPowerConfig.read(adt, environment: fixture.environment) else {
                return XCTFail("no power config")
            }
            ours.withUnsafeMutableBytes { raw in
                GPUInitData.fillHWDataB(GPUBuffer(raw.baseAddress!, size: size), power: power)
            }
        }
        let theirs = Array(fixture.hwDataB[0..<size])
        XCTAssertEqual(theirs.filter { $0 != 0 }.count, 391)
        XCTAssertEqual(ours.filter { $0 != 0 }.count, theirs.filter { $0 != 0 }.count,
                       "the fill wrote a different number of non-zero bytes")
        let differing = compare(ours, theirs, "hw-cal-b")
        XCTAssertLessThanOrEqual(differing, Self.hwDataBRatchet)
        if differing < Self.hwDataBRatchet {
            XCTFail("\(differing) differ, ratchet is \(Self.hwDataBRatchet) — lower it")
        }
    }

    func testGlobalsMatchWhatThisMachineBuilt() throws {
        let fixture = try load()
        let size = GlobalsLayout.size
        var ours = [UInt8](repeating: 0, count: size)
        withADT(fixture.adt) { adt in
            guard let power = GPUPowerConfig.read(adt, environment: fixture.environment) else {
                return XCTFail("no power config")
            }
            ours.withUnsafeMutableBytes { raw in
                GPUInitData.fillGlobals(GPUBuffer(raw.baseAddress!, size: size), power: power)
            }
        }
        let theirs = Array(fixture.globals[0..<size])
        XCTAssertEqual(theirs.filter { $0 != 0 }.count, 179)
        XCTAssertEqual(ours.filter { $0 != 0 }.count, theirs.filter { $0 != 0 }.count,
                       "the fill wrote a different number of non-zero bytes")
        let differing = compare(ours, theirs, "globals")
        XCTAssertLessThanOrEqual(differing, Self.globalsRatchet)
        if differing < Self.globalsRatchet {
            XCTFail("\(differing) differ, ratchet is \(Self.globalsRatchet) — lower it")
        }
    }

    /// Everything past the struct is zero in m1n1's buffer too, so the carve
    /// being bigger than the layout is not a source of difference.
    func testTheCarveIsZeroPastTheStruct() throws {
        let fixture = try load()
        for (name, bytes, size) in [("hw-cal-a", fixture.hwDataA, HWDataALayout.size),
                                    ("hw-cal-b", fixture.hwDataB, HWDataBLayout.size),
                                    ("globals", fixture.globals, GlobalsLayout.size)] {
            XCTAssertGreaterThanOrEqual(bytes.count, size, name)
            XCTAssertFalse(bytes[size...].contains { $0 != 0 }, "\(name) has bytes past its struct")
        }
    }
}

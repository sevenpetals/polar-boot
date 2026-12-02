// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
import Foundation
@testable import PolarBootCore

private func sha256Hex(_ input: [UInt8]) -> String {
    let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]
    func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
    var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                       0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
    var msg = input
    let bitLen = UInt64(msg.count) * 8
    msg.append(0x80)
    while msg.count % 64 != 56 { msg.append(0) }
    for shift in stride(from: 56, through: 0, by: -8) {
        msg.append(UInt8((bitLen >> shift) & 0xff))
    }
    var w = [UInt32](repeating: 0, count: 64)
    for chunk in stride(from: 0, to: msg.count, by: 64) {
        for i in 0..<16 {
            let o = chunk + i * 4
            w[i] = (UInt32(msg[o]) << 24) | (UInt32(msg[o + 1]) << 16) |
                   (UInt32(msg[o + 2]) << 8) | UInt32(msg[o + 3])
        }
        for i in 16..<64 {
            let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
            let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
            w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
        }
        var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
        for i in 0..<64 {
            let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
            let ch = (e & f) ^ (~e & g)
            let t1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
            let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
            let maj = (a & b) ^ (a & c) ^ (b & c)
            let t2 = s0 &+ maj
            hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
        }
        h[0] &+= a; h[1] &+= b; h[2] &+= c; h[3] &+= d
        h[4] &+= e; h[5] &+= f; h[6] &+= g; h[7] &+= hh
    }
    return h.map { String(format: "%08x", $0) }.joined()
}

/// The tree we prepare, against the tree m1n1 prepares from the same input on
/// the same machine.
///
///   POLAR_FIXTURES=~/polar-boot-assets/j313 swift test
///
/// The fixtures are captured by `Tools/capture_fixtures.py` in one boot
/// session: Apple's ADT, the input tree, and m1n1's output. This test runs
/// the *real* `DeviceTreePreparation.apply` over the first two and compares
/// the result with the third, so porting a fixup is a host-side edit with a
/// number that goes down, not a hardware run with a log to read.
///
/// They are not in the repository: an ADT carries the machine's serial
/// number, its MAC addresses and its Wi-Fi calibration.
final class ConformanceTests: XCTestCase {
    /// How many differences are still allowed. Every ported fixup lowers it;
    /// it may never go up. 122 is where it started, measured against m1n1's
    /// own output on a MacBookAir10,1. What cannot ever match is not counted
    /// here at all — see `allowances`, which is a closed list.
    ///
    /// The number is stable across captures: a fresh fixture set from another
    /// boot, with every per-boot carveout address different, lands on exactly
    /// the same figure.
    static let ratchet = 0

    // MARK: - the fixture set

    private struct Fixtures {
        let adt: [UInt8]
        let input: [UInt8]
        let golden: [UInt8]
        let facts: [String: [String]]
        /// Every line, in order, because the recorded answers repeat their key.
        let lines: [[String]]
    }

    private func load() throws -> Fixtures {
        guard let dir = ProcessInfo.processInfo.environment["POLAR_FIXTURES"] else {
            throw XCTSkip("set POLAR_FIXTURES to a directory from Tools/capture_fixtures.py")
        }
        let root = URL(fileURLWithPath: NSString(string: dir).expandingTildeInPath)
        func read(_ name: String) throws -> [UInt8] {
            [UInt8](try Data(contentsOf: root.appendingPathComponent(name)))
        }
        // One session, one manifest: three files from three boots differ in
        // every per-boot address, and an allowance written to paper over that
        // hides a real regression for good.
        let manifest = try String(contentsOf: root.appendingPathComponent("manifest.txt"),
                                  encoding: .utf8)
        var files: [String: [UInt8]] = [:]
        for name in ["adt.bin", "input.dtb", "m1n1.dtb", "facts.txt"] {
            let bytes = try read(name)
            let digest = sha256Hex(bytes)
            XCTAssertTrue(manifest.contains("\(digest)  \(name)"),
                          "\(name) is not the one the manifest was written for")
            files[name] = bytes
        }
        var facts: [String: [String]] = [:]
        var lines: [[String]] = []
        for line in String(decoding: files["facts.txt"]!, as: UTF8.self).split(separator: "\n") {
            let words = line.split(separator: " ").map(String.init)
            if let key = words.first { facts[key] = Array(words.dropFirst()) }
            if !words.isEmpty { lines.append(words) }
        }
        return Fixtures(adt: files["adt.bin"]!, input: files["input.dtb"]!,
                        golden: files["m1n1.dtb"]!, facts: facts, lines: lines)
    }

    // MARK: - a tree, flattened for comparison

    /// path -> (property name -> value), with phandle values replaced by the
    /// path they point at. Without that every `memory-region`, `iommus`,
    /// `power-domains` and `iommu-addresses` differs for no reason: the
    /// numbers are allocator artefacts on both sides.
    private struct Flat {
        var nodes: [String: [String: String]] = [:]
        var order: [String] = []
    }

    /// Property name -> (stride in cells, index of the phandle in each entry).
    private static let phandleShaped: [String: (Int, Int)] = [
        "memory-region": (1, 0), "iommus": (2, 0), "power-domains": (1, 0),
        "interrupt-parent": (1, 0), "iommu-addresses": (5, 0), "clocks": (1, 0),
        "pinctrl-0": (1, 0), "nvmem-cells": (1, 0), "post-init-providers": (1, 0),
        "panel": (1, 0), "cpu": (1, 0),
    ]

    private func flatten(_ bytes: [UInt8]) -> Flat {
        var flat = Flat()
        bytes.withUnsafeBufferPointer { buffer in
            let fdt = FDT(at: UInt64(UInt(bitPattern: buffer.baseAddress!)))!
            // phandle -> path, for both sides, so a reference compares by
            // what it names rather than by the number it happens to hold.
            var paths: [FDT.Node: String] = [fdt.root: ""]
            var byPhandle: [UInt32: String] = [:]
            fdt.forEachNode { node, parent in
                let name = String(decoding: fdt.name(of: node), as: UTF8.self)
                let path = node == fdt.root ? "/" : (paths[parent!]! + "/" + name)
                paths[node] = path == "/" ? "" : path
                if let p = fdt.property(node, "phandle")?.u32
                            ?? fdt.property(node, "linux,phandle")?.u32 {
                    byPhandle[p] = path
                }
                return true
            }
            fdt.forEachNode { node, _ in
                let path = node == fdt.root ? "/" : paths[node]!
                var properties: [String: String] = [:]
                fdt.forEachProperty(node) { name, value in
                    let key = String(decoding: name, as: UTF8.self)
                    if key == "phandle" || key == "linux,phandle" { return true }  // identity
                    properties[key] = render(key, value, byPhandle)
                    return true
                }
                flat.nodes[path] = properties
                flat.order.append(path)
                return true
            }
        }
        return flat
    }

    /// The `/memreserve/` entries, which the node walk above cannot see. Each
    /// loader's first two are its own working memory — the tree buffer and the
    /// image — and are expected to be at different addresses; anything after
    /// that is a statement about the machine and has to agree.
    private func reservations(_ bytes: [UInt8]) -> [(UInt64, UInt64)] {
        bytes.withUnsafeBufferPointer { buffer in
            let fdt = FDT(at: UInt64(UInt(bitPattern: buffer.baseAddress!)))!
            var out: [(UInt64, UInt64)] = []
            fdt.forEachReservation { address, size in out.append((address, size)) }
            return out
        }
    }

    private func render(_ name: String, _ value: FDTProperty,
                        _ byPhandle: [UInt32: String]) -> String {
        if let (stride, at) = Self.phandleShaped[name], value.length % (stride * 4) == 0 {
            var out: [String] = []
            var entry = 0
            while (entry + 1) * stride * 4 <= value.length {
                var cells: [String] = []
                for cell in 0..<stride {
                    let raw = value.u32(at: entry * stride + cell) ?? 0
                    if cell == at {
                        cells.append(byPhandle[raw].map { "->\($0)" } ?? "->?\(raw)")
                    } else {
                        cells.append(String(raw, radix: 16))
                    }
                }
                out.append(cells.joined(separator: ","))
                entry += 1
            }
            return out.joined(separator: " ")
        }
        return value.bytes.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - the machine's answers, recorded

    /// Two kinds of thing in the prepared tree do not come from any tree: the
    /// ATC PHY's calibration is in the fuse block, and the display carveouts'
    /// addresses exist only in a live IOMMU's page tables.
    /// `capture_fixtures.py` records both — the fuse words as they read, the
    /// page tables digested into contiguous runs — so the host can check the
    /// arithmetic instead of waiting for a hardware run to print it.
    ///
    /// A question nobody recorded is a test failure rather than a nil: "we
    /// asked the machine something m1n1 never needed to know" is exactly the
    /// signal worth having, and a nil would quietly turn into a missing
    /// property instead.
    private final class RecordedEnvironment: MachineEnvironment {
        private var registers: [UInt64: UInt32] = [:]
        private var mappings: [(iommu: UInt64, stream: Int, paddr: UInt64,
                                iova: UInt64, size: UInt64)] = []
        /// address -> the bytes iBoot left there, from a recorded file. Held in
        /// memory this object owns: a fixup is handed a pointer, and a pointer
        /// into an Array only lives as long as `withUnsafeBufferPointer`.
        private var blobs: [UInt64: UnsafeMutableBufferPointer<UInt8>] = [:]
        /// Separate from `recorded`: a fixture set can have registers and page
        /// tables but predate the blobs, and then nil is the honest answer.
        private(set) var recordedBytes = false
        /// Empty when the fixture set predates the recording: then nil answers
        /// are the honest ones and the properties stay missing.
        private(set) var recorded = false
        private(set) var unanswered: [String] = []

        init(_ lines: [[String]], blobs: [UInt64: [UInt8]] = [:]) {
            for (address, bytes) in blobs {
                let owned = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: bytes.count)
                _ = owned.initialize(from: bytes)
                self.blobs[address] = owned
            }
            recordedBytes = !blobs.isEmpty
            func number(_ s: String) -> UInt64? {
                s.hasPrefix("0x") ? UInt64(s.dropFirst(2), radix: 16) : UInt64(s)
            }
            for words in lines {
                switch words.first {
                case "register" where words.count == 3:
                    if let at = number(words[1]), let value = number(words[2]) {
                        registers[at] = UInt32(truncatingIfNeeded: value)
                        recorded = true
                    }
                case "mapping" where words.count == 6:
                    if let iommu = number(words[1]), let stream = number(words[2]),
                       let paddr = number(words[3]), let iova = number(words[4]),
                       let size = number(words[5]) {
                        mappings.append((iommu, Int(stream), paddr, iova, size))
                        recorded = true
                    }
                default:
                    break
                }
            }
        }

        func iommuAddress(iommu: UInt64, stream: Int, paddr: UInt64, size: UInt64) -> UInt64? {
            for run in mappings where run.iommu == iommu && run.stream == stream {
                guard paddr >= run.paddr, paddr + size <= run.paddr + run.size else { continue }
                return run.iova + (paddr - run.paddr)
            }
            if recorded {
                unanswered.append("iommu \(String(iommu, radix: 16)) stream \(stream) "
                                  + "paddr \(String(paddr, radix: 16))")
            }
            return nil
        }

        func register32(at address: UInt64) -> UInt32? {
            if let value = registers[address] { return value }
            if recorded { unanswered.append("register \(String(address, radix: 16))") }
            return nil
        }

        /// The recording is by address, and the caller gets exactly the length
        /// it asked for or nothing: a short answer would build a property that
        /// looks right and is truncated.
        func bytes(at address: UInt64, count: Int) -> UnsafeBufferPointer<UInt8>? {
            guard let blob = blobs[address], blob.count >= count else {
                if recordedBytes {
                    unanswered.append("bytes \(String(address, radix: 16)) x \(count)")
                }
                return nil
            }
            return UnsafeBufferPointer(start: blob.baseAddress!, count: count)
        }

        /// Somewhere for the GPU init data to be written. On the machine this
        /// is the carved region itself; here it is memory this object owns, so
        /// the conformance run really performs the fill rather than skipping it
        /// — which matters, because a fixup that cannot fill a region is
        /// supposed to leave it disabled, and a host that always answered nil
        /// would test the wrong branch for good. `written` lets a test look at
        /// what landed there.
        private(set) var written: [UInt64: UnsafeMutableRawBufferPointer] = [:]
        func writableMemory(at address: UInt64, count: Int) -> UnsafeMutableRawPointer? {
            guard count > 0 else { return nil }
            if let existing = written[address], existing.count >= count {
                return existing.baseAddress
            }
            let region = UnsafeMutableRawBufferPointer.allocate(byteCount: count,
                                                               alignment: 16)
            region.initializeMemory(as: UInt8.self, repeating: 0)
            written[address] = region
            return region.baseAddress
        }
        /// A recording was taken with the block powered; without one there
        /// is nothing to read and the fixup should skip rather than pretend.

        func powerOn(_ device: StaticString) -> Bool { recorded || recordedBytes }


        deinit {
            for (_, blob) in blobs { blob.deallocate() }
            for (_, region) in written { region.deallocate() }
        }

        func note(_ message: StaticString) {}
        func warn(_ message: StaticString) {}
    }

    // MARK: - what cannot be equal, and why

    /// A few things in the prepared tree can never match m1n1's byte for byte,
    /// and each one is allowed by name so that nothing else can hide behind
    /// the same excuse. An allowance still insists we write *something*: drop
    /// the property and it counts as missing again.
    private enum Reason: String {
        /// `dt_setup_mtd_phram` names these after m1n1's own heap pointers,
        /// and exposes m1n1's log buffer. There is nothing to reproduce.
        case m1n1Artifact = "m1n1's heap, named after pointers we do not have"
        /// Both sides pass a seed and neither can pass the other's. The
        /// lengths differ too: m1n1 asks the SEP for 128 bytes, we hand on the
        /// 64 iBoot left in the ADT.
        case entropy = "a seed, which is not supposed to be reproducible"
        /// Says which stage-2 loader handed the machine over, and that is us.
        case ourIdentity = "our identity, not m1n1's"
        /// We mark the ADT, our log, and the three GPU init-data buffers
        /// `no-map` where m1n1 leaves them mapped, so FreeBSD-via-U-Boot keeps
        /// them out of the kernel's RAM instead of allocating over them
        /// The `no-map` itself is an extra property the differ
        /// never scores; its one visible effect is that the three buffers and
        /// the log, which sit above the usable span, drop out of `/memory`,
        /// so m1n1's `/memory` `reg` lists them and ours does not.
        case freebsdNoMap = "no-map for FreeBSD, so /memory omits the buffers m1n1 keeps mapped"
    }

    /// Closed list. Anything not spelled out here is work, not an exception.
    private static let allowances: [(path: String, property: String?, reason: Reason)] = [
        ("/chosen", "rng-seed", .entropy),
        ("/chosen", "kaslr-seed", .entropy),
        ("/chosen", "asahi,m1n1-stage2-version", .ourIdentity),
        // The log buffer's node is ours now — it lands at the same address,
        // because the carvings match — and all that is left of the difference is
        // whose log it is. That is the shape a finished port leaves behind: not
        // an excused node, one excused word.
        ("/reserved-memory/flash@", "label", .ourIdentity),
        // `no-map` on the GPU buffers and our log takes them out of `/memory`;
        // m1n1 keeps them mapped, so its `/memory` `reg` is longer than ours.
        // The node name is the DRAM base: 0x800000000 on the J313 fixtures
        // this runs against; a t8152 fixture (DRAM at 0x10000000000) needs its
        // own entry. See `Reason.freebsdNoMap`.
        ("/memory@800000000", "reg", .freebsdNoMap),
    ]

    /// `property == nil` allows a whole node, matched by path prefix because
    /// the names carry per-boot addresses.
    ///
    /// `theirs` is the golden node's properties, and the `flash@` entry needs
    /// them: both phram nodes share that prefix, and only one of them is an
    /// artefact. The ADT's is reproducible — its address comes from boot_args —
    /// so it is compared like anything else, and only m1n1's log buffer, which
    /// lives wherever its heap put it, is allowed to be missing.
    private func allowance(_ path: String, _ property: String?,
                           _ theirs: [String: String]? = nil) -> Reason? {
        for entry in Self.allowances {
            if let wanted = entry.property {
                guard wanted == property else { continue }
                // A path ending in `@` is a prefix: these node names carry a
                // per-boot address.
                if entry.path.hasSuffix("@") {
                    // ... and only the log's, never the ADT's, whose label we
                    // reproduce exactly.
                    if path.hasPrefix(entry.path), theirs?["label"] != Self.adtLabel {
                        return entry.reason
                    }
                } else if entry.path == path {
                    return entry.reason
                }
            } else if property == nil && path.hasPrefix(entry.path) {
                return entry.reason
            }
        }
        return nil
    }

    /// "adt\0" as the flattener renders a string property.
    private static let adtLabel = "61647400"

    // MARK: - the comparison

    func testHowFarFromM1n1() throws {
        let fixtures = try load()
        let prepared = try prepare(fixtures)
        let ours = flatten(prepared)
        let theirs = flatten(fixtures.golden)

        var missingNodes: [String] = []
        var missingProperties: [(String, String)] = []
        var differing: [(String, String)] = []
        var extraNodes: [String] = []
        var allowed: [(String, String, Reason)] = []

        for path in theirs.order {
            guard let wanted = theirs.nodes[path] else { continue }
            guard let got = ours.nodes[path] else {
                if let reason = allowance(path, nil, wanted) { allowed.append((path, "", reason)) }
                else { missingNodes.append(path) }
                continue
            }
            for (name, value) in wanted {
                guard let mine = got[name] else { missingProperties.append((path, name)); continue }
                guard mine != value else { continue }
                if let reason = allowance(path, name, wanted) { allowed.append((path, name, reason)) }
                else { differing.append((path, name)) }
            }
        }
        for path in ours.order where theirs.nodes[path] == nil { extraNodes.append(path) }

        // The reservations, which the node walk cannot see and which a payload
        // very much can: U-Boot puts every one of them into its allocator
        // before it relocates itself.
        //
        // m1n1's first two are its own working memory — the tree buffer and its
        // image — and ours are at different addresses by construction. The host
        // fixture deliberately supplies neither (see `prepare`), so everything
        // *we* reserve here is a statement about the machine, and every one of
        // those has to agree with m1n1's.
        let theirOwn = 2
        func key(_ r: (UInt64, UInt64)) -> String { "\(r.0)/\(r.1)" }
        let mine: [(UInt64, UInt64)] = reservations(prepared)
        let wanted: [(UInt64, UInt64)] = Array(reservations(fixtures.golden).dropFirst(theirOwn))
        var theirKeys = Set<String>()
        for r in wanted { theirKeys.insert(key(r)) }
        var ourKeys = Set<String>()
        for r in mine { ourKeys.insert(key(r)) }
        var extraReservations: [(UInt64, UInt64)] = []
        var missingReservations: [(UInt64, UInt64)] = []
        for r in mine where !theirKeys.contains(key(r)) { extraReservations.append(r) }
        for r in wanted where !ourKeys.contains(key(r)) { missingReservations.append(r) }

        // A node m1n1 removes and we keep is a difference too: a payload
        // handed eight CPUs with a zero release address is worse off than one
        // handed the single CPU that is actually running.
        let differences = missingNodes.count + missingProperties.count
                        + differing.count + extraNodes.count
                        + extraReservations.count + missingReservations.count
        report(prepared: prepared, golden: fixtures.golden,
               missingNodes: missingNodes, missingProperties: missingProperties,
               differing: differing, extraNodes: extraNodes, allowed: allowed,
               extraReservations: extraReservations, missingReservations: missingReservations,
               ours: ours, theirs: theirs)
        XCTAssertLessThanOrEqual(differences, Self.ratchet,
                                 "the distance from m1n1's tree grew; lower it, do not raise the ratchet")
        if differences < Self.ratchet {
            print("*** the ratchet can come down to \(differences) ***")
        }
    }

    /// Run the real sequence over the fixture, the way the machine runs it.
    private func prepare(_ fixtures: Fixtures) throws -> [UInt8] {
        var blobs: [UInt64: [UInt8]] = [:]
        if let dir = ProcessInfo.processInfo.environment["POLAR_FIXTURES"] {
            let root = URL(fileURLWithPath: NSString(string: dir).expandingTildeInPath)
            for words in fixtures.lines where words.first == "bytes" && words.count == 4 {
                guard let at = UInt64(words[1].dropFirst(2), radix: 16),
                      let data = try? Data(contentsOf: root.appendingPathComponent(words[3]))
                else { continue }
                blobs[at] = [UInt8](data)
            }
        }
        let environment = RecordedEnvironment(fixtures.lines, blobs: blobs)
        defer {
            XCTAssertEqual(environment.unanswered, [],
                           "the fixups asked the machine something the fixture never recorded")
        }
        let capacity = DeviceTreePreparation.capacity(forTotalSize: fixtures.input.count, bootargs: 0)
        var out = [UInt8](repeating: 0, count: capacity)
        var written = 0
        let ram = fixtures.facts["ram"].map { (UInt64($0[0].dropFirst(2), radix: 16)!,
                                               UInt64($0[1].dropFirst(2), radix: 16)!) }
        // This test is a boot: the top-of-RAM allocator starts where iBoot said
        // RAM was, and nothing has been carved off it yet.
        if let ram = ram { TopOfMemory.start(base: ram.0, size: ram.1) }
        TopOfMemoryPlan.forget()
        let video = fixtures.facts["framebuffer"]!
        func number(_ s: String) -> UInt64 {
            s.hasPrefix("0x") ? UInt64(s.dropFirst(2), radix: 16)! : UInt64(s)!
        }
        fixtures.adt.withUnsafeBufferPointer { adtBytes in
            let adt = ADT(at: UInt64(UInt(bitPattern: adtBytes.baseAddress!)), size: adtBytes.count)
            fixtures.input.withUnsafeBufferPointer { input in
                let fdt = FDT(at: UInt64(UInt(bitPattern: input.baseAddress!)))!
                out.withUnsafeMutableBytes { raw in
                    var builder = FDTBuilder.open(fdt, into: raw.baseAddress!, capacity: capacity)!
                    let facts = MachineFacts(
                        adt: adt,
                        usableRAM: ram.map { (base: $0.0, size: $0.1) },
                        panel: FDTFramebuffer.Panel(base: number(video[0]),
                                                    width: Int(number(video[1])),
                                                    height: Int(number(video[2])),
                                                    strideBytes: Int(number(video[3])),
                                                    depth: number(video[4]) & 0xff),
                        virtualBase: fixtures.facts["virt-base"].map { number($0[0]) } ?? 0,
                        adtRegion: fixtures.facts["adt"].map { (base: number($0[0]),
                                                                size: number($0[1])) })
                    // ... and the carvings it does before preparing anything.
                    TopOfMemoryPlan.carveAll(adt: adt)
                    XCTAssertNil(DeviceTreePreparation.apply(&builder, facts: facts,
                                                             environment: environment))
                    XCTAssertNil(builder.view.validate())
                    written = builder.finish()
                }
            }
        }
        let tree = Array(out[0..<written])
        // Somewhere to point `dtc` at. The report can only print so much of a
        // long property before it stops being readable, and "which regions, in
        // what order" is exactly the kind of question that needs the whole
        // thing:  POLAR_DUMP=/tmp/ours.dtb swift test
        if let path = ProcessInfo.processInfo.environment["POLAR_DUMP"] {
            try? Data(tree).write(to: URL(fileURLWithPath: path))
            print("wrote our prepared tree to \(path)")
        }
        return tree
    }

    private func report(prepared: [UInt8], golden: [UInt8],
                        missingNodes: [String], missingProperties: [(String, String)],
                        differing: [(String, String)], extraNodes: [String],
                        allowed: [(String, String, Reason)],
                        extraReservations: [(UInt64, UInt64)],
                        missingReservations: [(UInt64, UInt64)],
                        ours: Flat, theirs: Flat) {
        let total = missingNodes.count + missingProperties.count + differing.count + extraNodes.count
                  + extraReservations.count + missingReservations.count
        print("""

        === distance from m1n1's tree ===
          size       \(prepared.count) ours / \(golden.count) theirs
          nodes      \(ours.order.count) ours / \(theirs.order.count) theirs
          missing nodes       \(missingNodes.count)
          missing properties  \(missingProperties.count)
          differing values    \(differing.count)
          extra nodes         \(extraNodes.count)
          extra reservations  \(extraReservations.count)
          missing reservations \(missingReservations.count)
          ------------------------------
          differ              \(total)   (ratchet \(Self.ratchet))
          allowed             \(allowed.count)
        """)
        for (address, size) in extraReservations {
            print("  we reserve memory m1n1 does not: \(String(address, radix: 16)) + \(String(size, radix: 16))")
        }
        for (address, size) in missingReservations {
            print("  m1n1 reserves memory we do not: \(String(address, radix: 16)) + \(String(size, radix: 16))")
        }
        if !allowed.isEmpty {
            print("\n  allowed, and why:")
            for (path, name, reason) in allowed {
                let what = name.isEmpty ? path : "\(path) \(name)"
                print("    \(what)  —  \(reason.rawValue)")
            }
        }
        if !missingNodes.isEmpty {
            print("\n  nodes m1n1 writes and we do not:")
            for path in missingNodes.prefix(20) { print("    \(path)") }
        }
        if !extraNodes.isEmpty {
            print("\n  nodes m1n1 removes and we keep:")
            for path in extraNodes.prefix(20) { print("    \(path)") }
        }
        var byArea: [String: Int] = [:]
        for (path, _) in missingProperties + differing {
            let parts = path.split(separator: "/")
            byArea[parts.last.map(String.init) ?? "/", default: 0] += 1
        }
        if !byArea.isEmpty {
            print("\n  properties still short, by node:")
            for (area, count) in byArea.sorted(by: { $0.value > $1.value }).prefix(20) {
                print("    \(count)\t\(area)")
            }
        }
        // The whole to-do list, one line each, when you are about to work on
        // it: POLAR_DETAIL=1 swift test
        if ProcessInfo.processInfo.environment["POLAR_DETAIL"] != nil {
            print("\n  every property, worst kind first:")
            for (path, name) in missingProperties.sorted(by: { $0.0 < $1.0 }) {
                print("    missing  \(path)  \(name)")
            }
            for (path, name) in differing.sorted(by: { $0.0 < $1.0 }) {
                let mine = ours.nodes[path]?[name] ?? ""
                let wanted = theirs.nodes[path]?[name] ?? ""
                print("    differs  \(path)  \(name)")
                print("             ours   \(mine.prefix(96))")
                print("             theirs \(wanted.prefix(96))")
            }
        }
        print("")
    }
}

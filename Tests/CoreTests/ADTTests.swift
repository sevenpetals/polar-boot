// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// Apple's own tree, the input half of every fixup the port is about to
/// bring over. Skipped unless REAL_ADT points at one:
///
///   REAL_ADT=~/polar-boot-assets/darwin/dtree swift test
final class ADTTests: XCTestCase {
    private func withADT<T>(_ body: (ADT) throws -> T) throws -> T {
        guard let path = ProcessInfo.processInfo.environment["REAL_ADT"] else {
            throw XCTSkip("set REAL_ADT to an Apple device tree to run this")
        }
        let bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))
        return try bytes.withUnsafeBufferPointer { buffer in
            let adt = ADT(at: UInt64(UInt(bitPattern: buffer.baseAddress!)), size: buffer.count)!
            return try body(adt)
        }
    }
    private func text(_ b: UnsafeBufferPointer<UInt8>) -> String {
        String(decoding: b, as: UTF8.self)
    }

    func testTheRootLooksLikeAnAppleTree() throws {
        try withADT { adt in
            XCTAssertGreaterThan(adt.propertyCount(adt.root), 4)
            XCTAssertGreaterThan(adt.childCount(adt.root), 4)
            XCTAssertEqual(text(adt.name(of: adt.root)), "device-tree")
            XCTAssertNotNil(adt.property(adt.root, "#address-cells"))
        }
    }

    func testEveryPropertyOfANodeCanBeNamed() throws {
        try withADT { adt in
            var names: [String] = []
            adt.forEachProperty(adt.root) { name, _ in names.append(text(name)); return true }
            XCTAssertEqual(names.count, adt.propertyCount(adt.root))
            XCTAssertTrue(names.contains("name"))
            XCTAssertTrue(names.contains("#address-cells"))
            // stopping early stops the walk
            var seen = 0
            adt.forEachProperty(adt.root) { _, _ in seen += 1; return seen < 3 }
            XCTAssertEqual(seen, 3)
        }
    }

    func testWalkingEveryNodeAndFindingParents() throws {
        try withADT { adt in
            var nodes = 0
            var deepest = ""
            var arm: ADT.Node? = nil
            adt.forEachNode { node, parent in
                nodes += 1
                if parent == adt.root, adt.property(node, "name") != nil,
                   text(adt.name(of: node)) == "arm-io" { arm = node }
                if nodes < 40 { deepest = text(adt.name(of: node)) }
                return true
            }
            _ = deepest
            XCTAssertGreaterThan(nodes, 50, "an Apple tree has hundreds of nodes")
            // the walk finds the same nodes the path lookup does
            let byPath = adt.node(atPath: "arm-io")
            XCTAssertEqual(arm, byPath)
            if let arm {
                XCTAssertEqual(adt.parent(of: arm), adt.root)
                var children = 0
                adt.forEachChild(arm) { _ in children += 1; return true }
                XCTAssertEqual(children, adt.childCount(arm))
            }
        }
    }

    func testParentsAgreeWithTheChildLists() throws {
        try withADT { adt in
            var checked = 0
            var wrong = 0
            adt.forEachNode { node, parent in
                guard let parent, checked < 200 else { return checked < 200 }
                checked += 1
                var found = false
                adt.forEachChild(parent) { child in
                    if child == node { found = true; return false }
                    return true
                }
                if !found { wrong += 1 }
                return true
            }
            XCTAssertGreaterThan(checked, 50)
            XCTAssertEqual(wrong, 0)
        }
    }

    func testCells() throws {
        try withADT { adt in
            let root = adt.cells(of: adt.root)
            XCTAssertEqual(root.address, 2)
            XCTAssertGreaterThanOrEqual(root.size, 1)
        }
    }
}

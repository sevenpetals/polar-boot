// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// The pmgr `devices` decoding, against entries copied byte for byte out of
/// the two trees: J313AP (t8103, `ps-regs`) and J813AP (t8142, `ps-groups`),
/// from standard Apple Silicon device trees. The tables are the same
/// for every unit of a model, so nothing here identifies a machine.
final class PMGRTableTests: XCTestCase {
    // J313AP /arm-io/pmgr: ps-regs triples 0..2 and the SIO, UART0, ATC0_USB entries.
    static let j313PsRegs: [UInt8] = [
        0x01, 0x00, 0x00, 0x00, 0x58, 0x00, 0x00, 0x00, 0xff, 0x3f, 0x00, 0x00,
        0x01, 0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff, 0x03, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0xff, 0xff, 0xff, 0xff,
    ]
    static let j313SIO: [UInt8] = [0x29, 0x00, 0x00, 0x00, 0x21, 0x00, 0x00, 0x00, 0x0a, 0x01, 0x19, 0x0b, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x22, 0x00, 0x00, 0x00, 0x00, 0x00, 0x53, 0x49, 0x4f, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
    static let j313UART0: [UInt8] = [0x01, 0x00, 0x00, 0x00, 0x2d, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0e, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x36, 0x00, 0x00, 0x00, 0x00, 0x00, 0x55, 0x41, 0x52, 0x54, 0x30, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
    static let j313ATC0USB: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x02, 0x01, 0xdd, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x01, 0x00, 0x00, 0x00, 0x00, 0x41, 0x54, 0x43, 0x30, 0x5f, 0x55, 0x53, 0x42, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]

    // J813AP /arm-io/pmgr: the three ps-groups triples and the same three devices.
    static let j813PsGroups: [UInt8] = [
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x30, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    ]
    static let j813SIO: [UInt8] = [0x10, 0x00, 0x00, 0x00, 0x3a, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xb0, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x42, 0x00, 0x00, 0x00, 0x00, 0x00, 0x53, 0x49, 0x4f, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
    static let j813UART0: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x5f, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x70, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x7a, 0x00, 0x00, 0x00, 0x00, 0x00, 0x55, 0x41, 0x52, 0x54, 0x30, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
    static let j813ATC0USB: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x45, 0x00, 0xd5, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xd0, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xd6, 0x00, 0x00, 0x00, 0x00, 0x00, 0x41, 0x54, 0x43, 0x30, 0x5f, 0x55, 0x53, 0x42, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]

    private func withTable(ps: [UInt8], psName: String, devices: [[UInt8]],
                           _ body: (PMGRTable) -> Void) {
        let root = SyntheticADT("device-tree")
        let pmgr = root.child("arm-io").child("pmgr")
        pmgr.bytes(psName, ps)
        pmgr.bytes("devices", devices.flatMap { $0 })
        root.withADT { adt in
            let node = adt.node(atPath: "arm-io/pmgr")!
            let table = PMGRTable(devices: adt.property(node, "devices")!,
                                  psTable: adt.property(node, psName == "ps-regs" ? "ps-regs" : "ps-groups")!,
                                  addressing: psName == "ps-regs" ? .psRegs : .psGroups)
            body(table)
        }
    }

    func testM1EntriesResolveThroughPsRegs() {
        withTable(ps: Self.j313PsRegs, psName: "ps-regs",
                  devices: [Self.j313SIO, Self.j313UART0, Self.j313ATC0USB]) { t in
            XCTAssertEqual(t.deviceCount, 3)
            XCTAssertEqual(String(decoding: t.name(1), as: UTF8.self), "UART0")
            XCTAssertEqual(t.id(1), 0x36)
            XCTAssertEqual(t.parents(1).0, 45)
            XCTAssertEqual(t.parents(1).1, 0)
            XCTAssertFalse(t.isVirtual(1))
            XCTAssertEqual(t.index(ofID: 0x22), 0)
            XCTAssertEqual(t.index(ofID: 0x104), 2)
            XCTAssertNil(t.index(ofID: 0x7a))
            // ATC0_USB: two u16 parents (258, 221), psreg 0, slot 8.
            XCTAssertEqual(t.parents(2).0, 258)
            XCTAssertEqual(t.parents(2).1, 221)
            let r = t.register(ofDevice: 2)
            XCTAssertEqual(r?.window, 1)
            XCTAssertEqual(r?.offset, 0x58 + 8 << 3)
            // UART0: psreg 4 -> (window 0, base 0x200), slot 0x0e.
            let u = t.register(ofDevice: 1)
            XCTAssertEqual(u?.window, 0)
            XCTAssertEqual(u?.offset, 0x200 + 0x0e << 3)
            XCTAssertNil(t.register(ofDevice: 3))
        }
    }

    func testM5EntriesResolveThroughPsGroups() {
        withTable(ps: Self.j813PsGroups, psName: "ps-groups",
                  devices: [Self.j813SIO, Self.j813UART0, Self.j813ATC0USB]) { t in
            XCTAssertEqual(t.addressing, .psGroups)
            // Bytes 10 and 11 are zero throughout this tree; the register is
            // group + 24-bit offset instead.
            XCTAssertEqual(t.byte(1, 10), 0)
            XCTAssertEqual(t.byte(1, 11), 0)
            let u = t.register(ofDevice: 1)
            XCTAssertEqual(u?.window, 0)
            XCTAssertEqual(u?.offset, 0x470)
            XCTAssertEqual(t.id(1), 0x7a)                   // uart0's clock-gates
            XCTAssertEqual(t.parents(1).0, 0x5f)
            // SIO is virtual on t8142 and follows parent 58.
            XCTAssertTrue(t.isVirtual(0))
            XCTAssertEqual(t.parents(0).0, 58)
            XCTAssertEqual(t.register(ofDevice: 0)?.offset, 0x2b0)
            // ATC0_USB sits in group 1 at 0xd0, with parents (69, 213).
            let a = t.register(ofDevice: 2)
            XCTAssertEqual(a?.window, 1)
            XCTAssertEqual(a?.offset, 0xd0)
            XCTAssertEqual(t.parents(2).0, 69)
            XCTAssertEqual(t.parents(2).1, 213)
            XCTAssertEqual(String(decoding: t.name(2), as: UTF8.self), "ATC0_USB")
        }
    }

    // J873gAP /arm-io/pmgr-child (pmgr2,t8152): the real SIO/GFX/AOP_UART0
    // entries. Word at 16 is [23:0] offset, [31:24] the reg-window index; there
    // is no ps-table. reg[0] resolves to 0x300700000 on the machine.
    static let m6SIO: [UInt8] = [0x10,0,0,0, 0x27,0,0,0, 0,0,0,0, 0,0,0,0, 0x40,0x08,0,0, 0,0,0,0, 0,0,0x33,0, 0,0,0,0, 0x53,0x49,0x4f,0,0,0,0,0,0,0,0,0,0,0,0,0]
    static let m6GFX: [UInt8] = [0x10,0,0,0, 0,0,0,0, 0,0,0,0, 0,0,0,0, 0x40,0x04,0,0x02, 0,0,0,0, 0,0,0x3f,0x01, 0,0,0,0, 0x47,0x46,0x58,0,0,0,0,0,0,0,0,0,0,0,0,0]
    static let m6AOPUART0: [UInt8] = [0x10,0,0,0, 0xe4,0,0,0, 0,0,0,0, 0,0,0,0, 0xe0,0x42,0,0x01, 0,0,0,0, 0,0,0xf5,0, 0,0,0,0, 0x41,0x4f,0x50,0x5f,0x55,0x41,0x52,0x54,0x30,0,0,0,0,0,0,0]

    // t8152 pmgr-child ps-groups: g0->reg_idx 0, g1->reg_idx 1, g2->reg_idx 48
    // (the real triples; only g0/g1 happen to equal the group number).
    static let m6PsGroups: [UInt8] = [
        0x00,0,0,0, 0,0,0,0, 0,0,0,0,
        0x01,0,0,0, 0,0,0,0, 0,0,0,0,
        0x30,0,0,0, 0,0,0,0, 0,0,0,0,
    ]

    func testPmgr2EntriesResolveByWindowAndName() {
        let root = SyntheticADT("device-tree")
        let child = root.child("arm-io").child("pmgr-child")
        child.bytes("devices", [Self.m6SIO, Self.m6GFX, Self.m6AOPUART0].flatMap { $0 })
        child.bytes("ps-groups", Self.m6PsGroups)
        root.withADT { adt in
            let node = adt.node(atPath: "arm-io/pmgr-child")!
            let t = PMGRTable(devices: adt.property(node, "devices")!,
                              psTable: adt.property(node, "ps-groups")!, addressing: .pmgr2)
            XCTAssertEqual(t.deviceCount, 3)
            // SIO group 0 -> reg 0, offset 0x840; GFX group 2 -> reg 48 (NOT 2),
            // offset 0x440; AOP_UART0 group 1 -> reg 1, offset 0x42e0.
            XCTAssertEqual(t.register(ofDevice: 0)?.window, 0)
            XCTAssertEqual(t.register(ofDevice: 0)?.offset, 0x840)
            XCTAssertEqual(t.register(ofDevice: 1)?.window, 48)
            XCTAssertEqual(t.register(ofDevice: 1)?.offset, 0x440)
            XCTAssertEqual(t.register(ofDevice: 2)?.window, 1)
            XCTAssertEqual(t.register(ofDevice: 2)?.offset, 0x42e0)
            XCTAssertEqual(t.id(0), 51)
            // node → entry is by name (case-insensitive) under pmgr2.
            "sio".utf8CString.withUnsafeBufferPointer { p in
                p.baseAddress!.withMemoryRebound(to: UInt8.self, capacity: 3) { u in
                    XCTAssertEqual(t.index(ofName: UnsafeBufferPointer(start: u, count: 3)), 0)
                }
            }
            "GFX".utf8CString.withUnsafeBufferPointer { p in
                p.baseAddress!.withMemoryRebound(to: UInt8.self, capacity: 3) { u in
                    XCTAssertEqual(t.index(ofName: UnsafeBufferPointer(start: u, count: 3)), 1)
                }
            }
        }
    }

    func testAGroupPastTheTableIsNil() {
        var odd = Self.j813UART0
        odd[19] = 7                                         // group 7 of 3
        withTable(ps: Self.j813PsGroups, psName: "ps-groups", devices: [odd]) { t in
            XCTAssertNil(t.register(ofDevice: 0))
        }
    }
}

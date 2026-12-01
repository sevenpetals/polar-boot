// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

final class DisplayBootPolicyTests: XCTestCase {
    private func scan(_ variables: String) -> DisplayBootPolicy {
        var policy = DisplayBootPolicy()
        var bytes = Array(variables.utf8)
        bytes += [0, 0, 0, 0]
        bytes.withUnsafeBytes { region in
            _ = PayloadScan.walk(region) { item in
                if case .variable(let value) = item { policy.consume(value) }
            }
        }
        return policy
    }

    func testNoFlagsLightsBothDisplays() {
        let policy = scan("")
        XCTAssertTrue(policy.hdmi)
        XCTAssertTrue(policy.dp)
    }

    func testExistingDPImageAlsoDefaultsHDMIOn() {
        let policy = scan("usb=0\npcie=0\ndp=1\n")
        XCTAssertTrue(policy.hdmi)
        XCTAssertTrue(policy.dp)
    }

    func testIndependentOptOuts() {
        XCTAssertFalse(scan("hdmi=0\n").hdmi)
        XCTAssertTrue(scan("hdmi=0\n").dp)
        XCTAssertTrue(scan("dp=0\n").hdmi)
        XCTAssertFalse(scan("dp=0\n").dp)
    }

    func testLastExplicitValueWins() {
        let policy = scan("hdmi=0\ndp=0\nhdmi=1\ndp=1\n")
        XCTAssertTrue(policy.hdmi)
        XCTAssertTrue(policy.dp)
        XCTAssertFalse(scan("hdmi=1\nhdmi=0\n").hdmi)
    }

    func testUnknownOrPartialValuesDoNotDisableDisplays() {
        let policy = scan("hdmi=00\ndp=off\nother=0\n")
        XCTAssertTrue(policy.hdmi)
        XCTAssertTrue(policy.dp)
    }
}

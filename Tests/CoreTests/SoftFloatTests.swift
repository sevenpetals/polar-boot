// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

import XCTest
@testable import PolarBootCore

/// m1n1's soft float, and the two things worth pinning about it: where it agrees
/// with real floating point, and where it knowingly does not.
///
/// The second half matters as much as the first. The GPU's power coefficients
/// have to come out as the bits m1n1 produces, and m1n1's arithmetic is not
/// IEEE754 — it truncates on multiply and divide, and biases up rather than
/// rounding to nearest on pack. Its own test module is headed "TODO: Fix failing
/// cases" with three cases commented out. So a test that only checked agreement
/// with `Float` would be testing the wrong thing, and would quietly pass if the
/// port drifted towards correctness and away from m1n1.
final class SoftFloatTests: XCTestCase {
    private func soft(_ value: Float) -> SoftFloat { SoftFloat(bits: value.bitPattern) }
    private func float(_ value: SoftFloat) -> Float { Float(bitPattern: value.bits) }

    /// The cases m1n1's own test module runs, as it runs them: all four
    /// operations, results identical to hardware float.
    private func agrees(_ a: Float, _ b: Float, _ file: StaticString = #filePath,
                        _ line: UInt = #line) {
        XCTAssertEqual(float(soft(a) + soft(b)), a + b, "\(a) + \(b)", file: file, line: line)
        XCTAssertEqual(float(soft(a) - soft(b)), a - b, "\(a) - \(b)", file: file, line: line)
        XCTAssertEqual(float(soft(a) * soft(b)), a * b, "\(a) * \(b)", file: file, line: line)
        XCTAssertEqual(float(soft(a) / soft(b)), a / b, "\(a) / \(b)", file: file, line: line)
    }

    func testTheCasesM1n1sOwnTestsCover() {
        agrees(1.123, 7.567)
        agrees(1.123, 1.456)
        agrees(7.567, 1.123)
        agrees(1.123, -7.567)
        agrees(1.123, -1.456)
        agrees(7.567, -1.123)
        agrees(-1.123, -7.567)
        agrees(-1.123, -1.456)
        agrees(-7.567, -1.123)
        agrees(1000.123, 0.001)
        agrees(1000.123, 0.0000001)
        agrees(0.0012, 1000.123)
        agrees(0.0000001, 1000.123)
        agrees(0, 1)
        agrees(1, 0)
        agrees(1, 1)
        agrees(2, .infinity)
        agrees(2, -.infinity)
        agrees(.infinity, 2)
        agrees(-.infinity, 2)
        agrees(.greatestFiniteMagnitude, 2)
        agrees(-.greatestFiniteMagnitude, 2)
        agrees(2, .leastNormalMagnitude)
    }

    /// The four cases m1n1 comments out of its own test list. They are recorded
    /// here rather than left out, because "this disagrees with hardware float"
    /// is the behaviour we are deliberately reproducing: a port that quietly
    /// fixed one would produce different bits from m1n1 for some machine's
    /// coefficients, and nothing else would notice.
    ///
    /// All four come down to two things this arithmetic does not have.
    func testTheCasesM1n1KnowsAreWrong() {
        func soft(_ v: Float) -> SoftFloat { SoftFloat(bits: v.bitPattern) }
        func value(_ v: SoftFloat) -> Float { Float(bitPattern: v.bits) }

        // There is no NaN. `div` checks the divisor's fraction first and
        // answers infinity, so 0/0 is +inf. (m1n1's `test(0., 0.)`.)
        XCTAssertTrue((Float(0) / Float(0)).isNaN)
        XCTAssertEqual(value(soft(0) / soft(0)), .infinity)

        // There are no subnormals. `is_zero` gives up below 2^-126, so anything
        // that would land in that range lands on zero instead — with the sign
        // kept. (m1n1's `test(2., f32::MAX)`, `test(2., f32::MIN)` and
        // `test(f32::MIN_POSITIVE, 2.)`.)
        XCTAssertEqual(value(soft(2) / soft(.greatestFiniteMagnitude)), 0)
        XCTAssertEqual(2 / Float.greatestFiniteMagnitude, 5.877472e-39)
        XCTAssertEqual(value(soft(2) / soft(-.greatestFiniteMagnitude)).sign, .minus)
        XCTAssertEqual(value(soft(2) / soft(-.greatestFiniteMagnitude)), 0)
        XCTAssertEqual(value(soft(.leastNormalMagnitude) / soft(2)), 0)
        XCTAssertEqual(Float.leastNormalMagnitude / 2, 5.877472e-39)

        // A subnormal that arrives as *input* is read as if it were normal,
        // because `unpack` sets the implicit bit unconditionally. Nothing in
        // the GPU's coefficients is anywhere near that small, which is why
        // neither m1n1 nor this cares.
        XCTAssertEqual(soft(.leastNonzeroMagnitude).bits, 1)
        XCTAssertEqual(value(soft(.leastNonzeroMagnitude) / soft(2)), 0)
    }

    /// Integers, which is how most of the coefficients start life: a perf-state
    /// count, a voltage in millivolts, a frequency.
    func testIntegersConvertExactly() {
        XCTAssertEqual(float(SoftFloat(0)), 0)
        XCTAssertEqual(float(SoftFloat(1)), 1)
        XCTAssertEqual(float(SoftFloat(8)), 8)
        XCTAssertEqual(float(SoftFloat(-220)), -220)
        XCTAssertEqual(float(SoftFloat(19278)), 19278)
        XCTAssertEqual(float(SoftFloat(1_278_000_000)), 1_278_000_000)
        XCTAssertEqual(float(SoftFloat(UInt64(0x7fff_ffff_ffff_ffff))), 9.223372e18)
    }

    /// The values this machine's own init data holds, worked out the way m1n1
    /// works them out. These are the bits in m1n1's dump, so they are the real
    /// acceptance test for the arithmetic — and three of them are exactly the
    /// kind of ratio that rounding would get wrong in the last bit.
    func testCoefficientsFromTheMachinesOwnInitData() {
        // ppm_filter_a = 1/12, ppm_filter_a_neg = 1 - that. m1n1 computes the
        // pair from the filter's time constant in periods.
        let twelfth = SoftFloat(1) / SoftFloat(12)
        XCTAssertEqual(twelfth.bits, Float(0.0833333358168602).bitPattern)
        XCTAssertEqual((SoftFloat(1) - twelfth).bits, Float(0.9166666865348816).bitPattern)

        // perf_filter_a = 1/5 and its complement, which is the pair the tree
        // shows as 0.20000000298023224 / 0.800000011920929.
        let fifth = SoftFloat(1) / SoftFloat(5)
        XCTAssertEqual(fifth.bits, Float(0.20000000298023224).bitPattern)
        XCTAssertEqual((SoftFloat(1) - fifth).bits, Float(0.800000011920929).bitPattern)

        // avg_power_filter_a = 1/125, whose complement is 0.9919999837875366 —
        // not 0.992, and that is the point.
        let oneOver125 = SoftFloat(1) / SoftFloat(125)
        XCTAssertEqual(oneOver125.bits, Float(0.00800000037997961).bitPattern)
        XCTAssertEqual((SoftFloat(1) - oneOver125).bits, Float(0.9919999837875366).bitPattern)

        // unk_6fc and friends are just 65536, and gpu_se_filter_a is 1/9.
        XCTAssertEqual(SoftFloat(65536).bits, Float(65536.0).bitPattern)
        XCTAssertEqual((SoftFloat(1) / SoftFloat(9)).bits, Float(0.1111111119389534).bitPattern)
        XCTAssertEqual((SoftFloat(1) - SoftFloat(1) / SoftFloat(9)).bits,
                       Float(0.8888888955116272).bitPattern)
    }

    /// Negation is a bit flip, including on zero, and the round trip through
    /// bits is the identity — which is what makes it safe to hold constants as
    /// bit patterns rather than as Swift literals.
    func testSignAndRoundTrip() {
        XCTAssertEqual((-SoftFloat(bits: 0x3f80_0000)).bits, 0xbf80_0000)
        XCTAssertEqual((-SoftFloat(bits: 0)).bits, 0x8000_0000)
        XCTAssertEqual(SoftFloat(bits: 0x4048_f5c3).bits, 0x4048_f5c3)
        XCTAssertEqual(float(SoftFloat(bits: 0x4048_f5c3)), 3.14)
    }
}

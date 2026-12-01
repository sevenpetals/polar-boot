// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Default-on M6 display policy. Hardware entry points reject other SoCs.
struct DisplayBootPolicy {
    var hdmi = true
    var dp = true

    mutating func consume(_ variable: UnsafeRawBufferPointer) {
        if matches(variable, "hdmi=0") { hdmi = false }
        if matches(variable, "hdmi=1") { hdmi = true }
        if matches(variable, "dp=0") { dp = false }
        if matches(variable, "dp=1") { dp = true }
    }

    private func matches(_ variable: UnsafeRawBufferPointer, _ text: StaticString) -> Bool {
        text.withUTF8Buffer { bytes in
            guard variable.count == bytes.count else { return false }
            for i in 0..<bytes.count where variable[i] != bytes[i] { return false }
            return true
        }
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Who we are, in one string.
//
// The banner prints it, the monitor's `version` command answers with it, and
// it goes into the prepared tree as `/chosen/asahi,m1n1-stage2-version` — the
// one property that tells a booted system which loader handed it the machine.
// Three readers, one spelling, because a version that disagrees with itself is
// worse than no version at all.

enum Build {
    /// Backed by `BuildStamp`, which the Makefile regenerates with the git hash
    /// for the image so the banner and `version` say exactly which commit runs.
    static var version: StaticString { BuildStamp.version }
}

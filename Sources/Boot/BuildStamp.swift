// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The version stamp, kept apart from Build.swift so the Makefile can regenerate
// it with the git hash for the image build (it excludes this checked-in file and
// compiles a generated one in its place — see the swift.o rule). This default is
// what the host unit tests compile, where a hash would only add churn.
enum BuildStamp {
    static let version: StaticString = "polar-boot 0.1"
}

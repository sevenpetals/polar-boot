// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The things a fixup needs that are not data: a live IOMMU lookup, a register,
// a stretch of memory nobody put in a tree, and somewhere to complain.
//
// Deliberately small — anything that can be enumerated belongs in
// `MachineFacts`, where a fixture can stand in for it. What cannot is a
// question only the hardware can answer: where a coprocessor's DART has
// mapped a physical carveout, which m1n1 answers by walking the live page
// tables. On the host that is replayed from a recording, and a question
// nobody recorded is a test failure rather than a nil — "we asked for
// something m1n1 never needed" is exactly the signal worth having.
//
// Generic, never `any`: Embedded Swift specialises it and nothing is boxed.

protocol MachineEnvironment {
    /// Where `paddr` is mapped, in one piece, for the IOMMU whose registers
    /// are at `iommu` and for `stream`. nil means "no such mapping" — or, on a
    /// host, "nobody can look" — and either way it is a skip, not a failure.
    ///
    /// The caller reads `iommu` and `stream` out of the device's `iommus`
    /// property, so this stays the one question that is genuinely about live
    /// hardware: only the page tables know the answer.
    func iommuAddress(iommu: UInt64, stream: Int, paddr: UInt64, size: UInt64) -> UInt64?
    /// A 32-bit read of somewhere the ADT only names by address: the ATC
    /// PHY's calibration is in the fuse block and nowhere else. nil means
    /// "not readable from here", which is a skip — on the host nothing is.
    func register32(at address: UInt64) -> UInt32?
    /// Bytes iBoot left somewhere and only named by address: the SEP's
    /// manifests are in iBoot's own region above the top of usable RAM, which
    /// is not in any tree and not in the memory we describe. nil means "not
    /// readable from here" — a skip, not a failure — and the returned buffer is
    /// only good for the length of the fixup that asked.
    func bytes(at address: UInt64, count: Int) -> UnsafeBufferPointer<UInt8>?
    /// Memory at a physical address that a fixup may *write*, for the one thing
    /// in the tree that is not a description of something else: the GPU
    /// firmware's init data, which we allocate and then have to fill.
    ///
    /// nil means "cannot write there", and a fixup that cannot fill a region
    /// must leave it disabled rather than point the driver at whatever was
    /// lying around. On the machine this is the address itself, mapped if the
    /// boot-time map did not already reach it.
    func writableMemory(at address: UInt64, count: Int) -> UnsafeMutableRawPointer?
    /// Turn a block on so its registers can be read at all, naming it the way
    /// Apple's tree does (`sgx`). false means "not powered", and then nothing
    /// may read from it: on this hardware an unpowered register is a data
    /// abort, not a zero, so a fixup that skips this does not get a wrong
    /// answer, it halts the machine.
    ///
    /// It is a question for the environment and not for a fixup because it
    /// changes what the hardware is doing, and a host has nothing to change.
    func powerOn(_ device: StaticString) -> Bool
    func note(_ message: StaticString)
    func warn(_ message: StaticString)
}

/// For the trees that need no hardware question answered.
struct NoEnvironment: MachineEnvironment {
    func iommuAddress(iommu: UInt64, stream: Int, paddr: UInt64, size: UInt64) -> UInt64? { nil }
    func register32(at address: UInt64) -> UInt32? { nil }
    func bytes(at address: UInt64, count: Int) -> UnsafeBufferPointer<UInt8>? { nil }
    func writableMemory(at address: UInt64, count: Int) -> UnsafeMutableRawPointer? { nil }
    func powerOn(_ device: StaticString) -> Bool { false }
    func note(_ message: StaticString) {}
    func warn(_ message: StaticString) {}
}

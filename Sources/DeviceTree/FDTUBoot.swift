// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// What U-Boot needs in the tree before it can say anything at all.
//
// U-Boot binds no driver before it relocates itself unless the node asks for
// it, so a console it cannot bind that early is no console: it dies between
// the jump and its banner, and the machine goes silent in a way that looks
// exactly like a payload that never started. m1n1's kboot marks the console
// and the power domains it hangs off; so do we.
//
// Pure logic over `FDTEditor`. The caller supplies `set`, which writes one
// empty property on one node and swaps in the rebuilt tree — nodes are named
// by phandle because after the first rebuild every offset has moved.

enum FDTUBoot {
    /// Both spellings: the old one and the one the bindings settled on.
    static let properties: (StaticString, StaticString) = ("u-boot,dm-pre-reloc", "bootph-all")
    static let maxDomains = 8

    /// Mark /chosen's console and its power domains for early binding.
    /// Returns false only if an edit failed; a tree with no `serial0` alias
    /// is not an error, it is a tree U-Boot will not be booting.
    static func markConsoleEarly(_ builder: inout FDTBuilder) -> Bool {
        guard let console = builder.view.node(atPath: "serial0") else { return true }

        // The domains, breadth first, following each one's own domains.
        // Eight is four more than this chain has ever been.
        var domains = (UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0))
        var count = 0
        let view = builder.view
        withUnsafeMutableBytes(of: &domains) { raw in
            let list = raw.baseAddress!.assumingMemoryBound(to: UInt32.self)
            func push(_ p: UInt32) {
                guard count < maxDomains else { return }
                for i in 0..<count where list[i] == p { return }
                list[count] = p
                count += 1
            }
            func collect(_ node: FDT.Node) {
                guard let pds = view.property(node, "power-domains") else { return }
                var i = 0
                while let p = pds.u32(at: i) { push(p); i += 1 }
            }
            collect(console)
            var visited = 0
            while visited < count {
                let phandle = list[visited]
                visited += 1
                if let node = view.node(phandle: phandle) { collect(node) }
            }
        }

        guard mark(&builder, .path(FDT.buf("serial0"))) else { return false }
        return withUnsafeBytes(of: &domains) { raw -> Bool in
            let list = raw.baseAddress!.assumingMemoryBound(to: UInt32.self)
            for i in 0..<count {
                // The domain itself, and the controller it lives in.
                guard mark(&builder, .phandle(list[i])),
                      mark(&builder, .parentOfPhandle(list[i])) else { return false }
            }
            return true
        }
    }

    private static func mark(_ builder: inout FDTBuilder, _ target: FDTBuilder.Target) -> Bool {
        guard let node = builder.node(target) else { return false }
        defer { builder.release(node) }
        return builder.setEmpty(node, FDT.buf(properties.0)) && builder.setEmpty(node, FDT.buf(properties.1))
    }
}

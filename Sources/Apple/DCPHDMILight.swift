// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The second half of HDMI bring-up: once the pipeline is up and the dptx
// link is plugged, choose a mode from the DCPAV dictionaries, put up a BGRA
// surface and swap it in. This is the on-device orchestration that strings
// together the pieces built and tested elsewhere (IOMFBSwap, DCPAVMode,
// DCPDPTX) — it cannot be unit-tested, so it is verified on the M6.
//
// HDMI bring-up, framebuffer allocation, and DART buffer mapping.
//
// Known risks to settle on the machine (documented, not yet verified):
//  - the ep 0x37 / ep 0x2a interleave during the dptx `plug` step still uses
//    DCPDPTX's own loop, which drops any IOMFB (0x37) message that lands in
//    that window; the proper fix is one shared per-endpoint queue;
//  - the t8152 dptx PHY programming (SetLinkRate/SetActiveLaneCount) is not
//    done (DCPDPTX.runPHY logs only) — training may need it;
//  - the own surface is cleaned to PoC here, since Apple's display DMA is not
//    cache-coherent.

import _Volatile

extension DCP {
    /// Where our dart-disp0 / dart-dcp scanout and command-buffer IOVAs start
    /// (DCP_FB_IOVA_FLOOR in the oracle).
    static let fbIOVAFloor: UInt64 = 0x1000_0000

    /// Find the display engine's DART (dart-disp0, or dart-dispextN) and its
    /// piodma stream from the engine's iommu-parent list: [0] is the mapper
    /// for stream 0, [1] the piodma one (stream 16).
    func findDispDART() -> Bool {
        if dispDart != nil { return true }
        guard let adt = Platform.adt, let armIO = Platform.armIO,
              let disp0 = adt.node(atPath: dispPath),
              let iommu = adt.property(disp0, "iommu-parent"),
              let ph0 = iommu.u32(at: 0),
              let (mapper0, owner0) = adt.nodeAndParent(withPhandle: ph0), let dartNode = owner0,
              let dart = DART.from(adt, armIO: armIO, node: dartNode) else { return false }
        dispDart = dart
        dispStream = Int(adt.property(mapper0, "reg")?.u32 ?? 0)
        if let ph1 = iommu.u32(at: 1), let (mapper1, _) = adt.nodeAndParent(withPhandle: ph1) {
            piodmaStream = Int(adt.property(mapper1, "reg")?.u32 ?? 16)
        }
        let vm = adt.property(dartNode, "vm-base")
        dispVmBase = (vm?.length == 8 ? vm?.u64 : (vm?.u32).map { UInt64($0) }) ?? 0
        dart.clearError()
        if tracing {
            Console.write("  dcp: display dart stream "); Console.writeDecimal(UInt64(dispStream))
            Console.write(" piodma "); Console.writeDecimal(UInt64(piodmaStream))
            Console.write(" vm-base "); Console.writeHex(dispVmBase, digits: 12); Console.putByte(0x0a)
        }
        return true
    }

    /// A free run of IOVAs clear in both DARTs/streams (own_alloc's
    /// find_iova_both, and map_buf's both-streams search).
    func freeIOVABoth(_ a: DART, _ sa: Int, _ b: DART, _ sb: Int, bytes: UInt64,
                      from floor: UInt64 = DCP.fbIOVAFloor) -> UInt64? {
        let pages = (bytes + 0x3fff) / 0x4000
        var iova = floor
        while iova + pages * 0x4000 <= DCP.iovaLimit {
            var clear = true
            var p: UInt64 = 0
            while p < pages {
                if a.translate(stream: sa, iova: iova + p * 0x4000) != nil
                    || b.translate(stream: sb, iova: iova + p * 0x4000) != nil {
                    iova += (p + 1) * 0x4000
                    clear = false
                    break
                }
                p += 1
            }
            if clear { return iova }
        }
        return nil
    }

    /// Our BGRA scanout surface, mapped at one IOVA in dart-dcp and
    /// dart-disp0 (own_alloc). device address = iova | dart-disp0 vm-base.
    func allocateOwnSurface(width: Int, height: Int) -> Bool {
        guard let disp = dispDart else { return false }
        let stride = UInt64(width * 4)
        let bytes = (stride * UInt64(height) + 0x3fff) & ~0x3fff
        let pages = bytes / 0x4000
        guard let phys = PageAllocator.allocate(pages: pages),
              let iova = freeIOVABoth(self.dart, self.stream, disp, dispStream, bytes: bytes) else { return false }
        guard self.dart.map(stream: self.stream, iova: iova, to: phys, pages: Int(pages)),
              disp.map(stream: dispStream, iova: iova, to: phys, pages: Int(pages)) else { return false }
        ownPhysical = phys.raw
        ownSize = bytes
        ownDeviceAddress = iova | dispVmBase
        ownWidth = width
        ownHeight = height
        if tracing {
            Console.write("  dcp: own surface pa "); Console.writeHex(ownPhysical, digits: 10)
            Console.write(" dva "); Console.writeHex(ownDeviceAddress, digits: 12); Console.putByte(0x0a)
        }
        return true
    }

    /// D201 map_buf(id): map an allocated buffer into dart-disp0 sid 0 and the
    /// piodma stream (sid 16), at one IOVA free in both, or the first swap
    /// raises apiodma AxiErr and the screen is all green.
    func mapBuf(_ c: IOMFBCall) {
        let id = Int(u32(c.input, 0))
        guard id > 0, id <= buffers.count, let disp = dispDart else { put32(c.output, 0xc, 1); return }
        if bufferDispDVA[id - 1] == 0 {
            let pa = buffers[id - 1].physical
            let bytes = buffers[id - 1].size
            let pages = Int((bytes + 0x3fff) / 0x4000)
            guard let iova = freeIOVABoth(disp, dispStream, disp, piodmaStream, bytes: bytes),
                  disp.map(stream: dispStream, iova: iova, to: PhysicalAddress(pa), pages: pages),
                  disp.map(stream: piodmaStream, iova: iova, to: PhysicalAddress(pa), pages: pages) else {
                put32(c.output, 0xc, 1); return
            }
            bufferDispDVA[id - 1] = iova | dispVmBase
        }
        put64(c.output, 4, bufferDispDVA[id - 1])
        put32(c.output, 0xc, 0)
    }

    /// BGRA colour bars in a white frame, cleaned to PoC for the display DMA.
    /// Hand the lit surface to the console: from here on the screen shows
    /// what the serial line shows.
    func attachConsole(width w: Int, height h: Int) {
        guard ownPhysical != 0 else { return }
        FramebufferConsole.attach(address: ownPhysical, width: w, height: h, strideBytes: w * 4,
                                  flush: { a, n in DCP.cleanForScanout(a, n) })
        CPU.dsb()
        // What `boot` describes as the payload's /chosen/framebuffer: x8r8g8b8,
        // inside usable RAM, so it goes out with a /memreserve/ as well.
        Framebuffer.current = Framebuffer(base: UInt(ownPhysical), width: w, height: h,
                                          strideBytes: w * 4, depth: 32)
        Console.write("console: "); Console.writeDecimal(UInt64(FramebufferConsole.columns))
        Console.write("x"); Console.writeDecimal(UInt64(FramebufferConsole.lines)); Console.writeLine(" on the screen")
    }

    /// The display engine reads DRAM, not our cache.
    static func cleanForScanout(_ address: UInt64, _ bytes: Int) {
        var a = address & ~63
        while a < address + UInt64(bytes) { CPU.Cache.cleanToPoC(a); a += 64 }
    }

    func paintSurface() {
        guard ownPhysical != 0, let p = UnsafeMutableRawPointer(bitPattern: UInt(ownPhysical)) else { return }
        let w = ownWidth, h = ownHeight, stride = ownWidth * 4
        // (R, G, B); stored 0xffRRGGBB -> little-endian bytes B,G,R,A = BGRA.
        let bars: [(UInt8, UInt8, UInt8)] = [
            (255, 255, 255), (255, 255, 0), (0, 255, 255), (0, 255, 0),
            (255, 0, 255), (255, 0, 0), (0, 0, 255), (0, 0, 0),
        ]
        for y in 0..<h {
            for x in 0..<w {
                let px: UInt32
                if x < 8 || y < 8 || x >= w - 8 || y >= h - 8 {
                    px = 0xffff_ffff
                } else {
                    let b = bars[(x * 8) / max(w, 1)]
                    px = 0xff00_0000 | UInt32(b.0) << 16 | UInt32(b.1) << 8 | UInt32(b.2)
                }
                p.storeBytes(of: px.littleEndian, toByteOffset: y * stride + x * 4, as: UInt32.self)
            }
        }
        var off: UInt64 = 0
        while off < ownSize { CPU.Cache.cleanToPoC(ownPhysical + off); off += 64 }
        CPU.dsb()
    }

    /// swap_start_dcp (A406) then swap_submit_dcp (A407) for the own surface.
    func swap(width: Int, height: Int) -> Bool {
        var startIn = [UInt8](repeating: 0, count: IOMFBSwap.startInputSize)
        var startOut = [UInt8](repeating: 0, count: IOMFBSwap.startOutputSize)
        let r1 = startIn.withUnsafeBytes { i in
            startOut.withUnsafeMutableBytes { o in call("swap_start_dcp", input: i, output: o) }
        }
        guard r1 == .ok else { Console.writeLine("dcp: swap_start refused"); return false }
        let swapID = startOut.withUnsafeBytes { IOMFBSwap.startSwapID($0) }

        var submit = [UInt8](repeating: 0, count: IOMFBSwap.submitSize)
        var out = [UInt8](repeating: 0, count: IOMFBSwap.submitOutputSize)
        _ = submit.withUnsafeMutableBytes {
            IOMFBSwap.submit(into: $0, swapID: swapID, surfaceDVA: ownDeviceAddress,
                             srcWidth: UInt32(width), srcHeight: UInt32(height),
                             width: UInt32(width), height: UInt32(height))
        }
        let r2 = submit.withUnsafeBytes { i in
            out.withUnsafeMutableBytes { o in call("swap_submit_dcp", input: i, output: o) }
        }
        if tracing {
            let st = out.withUnsafeBytes { IOMFBSwap.submitStatus($0) }
            Console.write("  dcp: swap_submit status "); Console.writeHex(UInt64(st), digits: 8); Console.putByte(0x0a)
        }
        return r2 == .ok
    }

    /// Pump the IOMFB link (which also services ep 0x2a now) until `flag` or
    /// the deadline.
    private func waitFlag(_ flag: () -> Bool, milliseconds: UInt64) -> Bool {
        let deadline = Timer.now &+ Timer.ticks(milliseconds: milliseconds)
        while !flag() && Timer.now < deadline { _ = link?.pump() }
        return flag()
    }

    /// The whole thing: pipeline -> dptx plug -> wait D575 -> pick mode ->
    /// setPowerState + set_digital_out_mode -> wait D576 -> swap -> wait D594.
    /// `maxWidth`/`maxHeight` cap the mode (vt's default is 4096x2400).
    @discardableResult
    func lightHDMI(maxWidth: UInt32 = 4096, maxHeight: UInt32 = 2400) -> Bool {
        guard startPipeline() else { return false }
        guard findDispDART() else { Console.writeLine("dcp: no dart-disp0"); return false }
        // Native dptx-port connect to the internal dptx-phy (target 0x8040);
        // no TypeCDP, so the firmware drives the dptx-phy (as it does at boot).
        // The internal dptx-phy, driven from the firmware's apcalls (m1n1 dptx_phy.c).
        let phy = DPTXPhy.powerUp()
        phy?.tracing = tracing
        guard plugDP(target: DPTX.targetDefault, typec: nil, rateCap: TypeCDPLayout.rateHBR2, drivePHY: false,
                     dptxPhy: phy) else {
            Console.writeLine("dcp: HDMI dptx connect failed"); return false
        }
        if !waitFlag({ self.plugged }, milliseconds: 20_000) {
            Console.writeLine("dcp: no hotPlug_notify (no sink?)"); return false
        }
        Timer.delay(microseconds: 1_000_000)        // let the DCPAV dicts land
        _ = link?.pump()

        var color: UInt32 = 3, timing: UInt32 = 89, w = 1280, h = 720
        if let m = avp.pick(maxWidth: maxWidth, maxHeight: maxHeight) {
            color = m.color; timing = m.timing; w = Int(m.width); h = Int(m.height)
        } else {
            Console.writeLine("dcp: no mode in DCPAV dicts; trying timing 89 colour 3 (1280x720)")
        }
        if tracing {
            Console.write("dcp: mode timing "); Console.writeDecimal(UInt64(timing))
            Console.write(" colour "); Console.writeDecimal(UInt64(color))
            Console.write(" = "); Console.writeDecimal(UInt64(w)); Console.write("x"); Console.writeDecimal(UInt64(h))
            Console.putByte(0x0a)
        }

        guard allocateOwnSurface(width: w, height: h) else { Console.writeLine("dcp: own surface failed"); return false }
        paintSurface()

        var power = [UInt8](repeating: 0, count: 16); power[0] = 1
        _ = power.withUnsafeBytes { call("setPowerState", input: $0) }
        var mode = [UInt8](repeating: 0, count: 8)
        mode.withUnsafeMutableBytes { put32($0, 0, color); put32($0, 4, timing) }
        guard mode.withUnsafeBytes({ call("set_digital_out_mode", input: $0) }) == .ok else {
            Console.writeLine("dcp: set_digital_out_mode failed"); return false
        }
        _ = waitFlag({ self.poweredOn }, milliseconds: 20_000)   // D576; swap anyway on timeout

        let before = swapsCompleted
        guard swap(width: w, height: h) else { return false }
        let lit = waitFlag({ self.swapsCompleted != before }, milliseconds: 5_000)
        Console.write("dcp: HDMI "); Console.writeDecimal(UInt64(w)); Console.write("x"); Console.writeDecimal(UInt64(h))
        Console.writeLine(lit ? " lit (swap complete)" : " swapped (completion not confirmed)")
        if lit { attachConsole(width: ownWidth, height: ownHeight) }
        return true
    }
}

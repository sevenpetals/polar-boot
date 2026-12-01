// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// DCP: the display coprocessor, driven far enough to light an external
// screen without iBoot's help. On the M6 Mac mini (t8152) iBoot leaves HDMI
// dark on a normal boot, so the only way to a picture is the one macOS
// takes: the IOMFB framebuffer service on endpoint 0x37.
//
// Display coprocessor bring-up sequence, verified on M6 HDMI. The whole
// sequence there is
//
//   takeover -> IOMFB link -> start_signal -> setPowerState(1)
//     -> dptx-port connect + hotplug -> hotPlug_notify_gated
//     -> set_digital_out_mode -> powerstate_notify(1, 1) -> swap
//
// and this file carries the first part of it: HDMI power through the SMC,
// taking over the running DCP, the IOMFB link (IOMFBLink.swift),
// start_signal with the nested bring-up calls of start_hardware_boot, and
// setPowerState. The dptx-port endpoint
// (0x2a, which answers the firmware's link-training calls), the DCPAV
// dictionaries, mode choice and the swap are handled in companion files.

final class DCP: IOMFBPort {
    let rtkit: RTKit
    let dart: DART
    let stream: Int
    /// What the DCP adds to every IOVA it is given: dart-dcp's `vm-base`,
    /// 1 << 40 on t8152. The tables themselves are indexed without it.
    let deviceAddressBase: UInt64
    let isT8152: Bool
    /// The display engine this DCP drives: `/arm-io/disp0` for the built-in
    /// one, `dispextN` for a DCPEXT. mapDeviceMemoryWithIndex indexes its
    /// `reg`, and its iommu-parent is the DART the swap surface lives in.
    let dispPath: StaticString
    /// What rt_bandwidth_setup_ap answers: the display engine's
    /// bandwidth-request register in the PMC (macOS "IOMFB Int RTBandwidth").
    let bandwidthRequest: UInt64
    private(set) var link: IOMFBLink<DCP>? = nil
    private(set) var dptx: DCPDPTX? = nil
    var tracing = true

    /// Buffers allocate_buffer handed out; the id is the index plus one.
    var buffers: [(physical: UInt64, size: UInt64, deviceAddress: UInt64)] = []
    /// Each buffer's device address in dart-disp0 once map_buf mapped it, 0
    /// until then; parallel to `buffers`.
    var bufferDispDVA: [UInt64] = []

    /// The dcpdptx-port channel `plugDP` connected on (0: none yet).
    var dpChannel: UInt16 = 0

    /// start_signal is sent once: `dcp start` then `dcp hdmi` must not repeat it.
    private(set) var pipelineStarted = false

    /// Set by the firmware's callbacks; the bring-up waits on them.
    var plugged = false
    private(set) var poweredOn = false
    private(set) var swapsCompleted = 0

    /// The DCPAV dictionaries the firmware streams around a plug; the mode is
    /// chosen from these.
    let avp = DCPAVStore()
    /// The dptx-port driver, once the plug step has run.
    // (declared in the class so the HDMI light sequence can reach it.)

    /// dart-disp0 — the display's IOMMU. The swap surface and the IOMFB
    /// command buffers live here; the latter also in its piodma stream.
    var dispDart: DART? = nil
    var dispStream = 0
    var piodmaStream = 16
    var dispVmBase: UInt64 = 0

    /// Our BGRA scanout surface, mapped in dart-dcp and dart-disp0.
    var ownPhysical: UInt64 = 0
    var ownDeviceAddress: UInt64 = 0
    var ownSize: UInt64 = 0
    var ownWidth = 0
    var ownHeight = 0

    /// Our IOVAs start well clear of what iBoot left mapped.
    static let iovaFloor: UInt64 = 0x1000_0000
    static let iovaLimit: UInt64 = 0x10_0000_0000

    /// AFK endpoints in native framing (DCPNative), serviced from the one
    /// mailbox they share with the IOMFB link.
    var endpoints: [DCPNativeEndpoint] = []
    /// IOMFB messages that arrived while something else was reading the
    /// mailbox; `receive` hands these out first.
    private var iomfbPending: [UInt64] = []

    private init(rtkit: RTKit, dart: DART, stream: Int, deviceAddressBase: UInt64, isT8152: Bool,
                 dispPath: StaticString, bandwidthRequest: UInt64) {
        self.rtkit = rtkit
        self.dart = dart
        self.stream = stream
        self.deviceAddressBase = deviceAddressBase
        self.isT8152 = isT8152
        self.dispPath = dispPath
        self.bandwidthRequest = bandwidthRequest
    }

    // MARK: - HDMI power

    /// The Mac mini's HDMI port hangs off a DP-to-HDMI converter (the PCON)
    /// whose power, and the connector's +5V, are SMC GPIOs behind the 8-byte
    /// key `pcIO`. Without +5V the sink never raises HPD and nothing after
    /// this can work. The values are what macOS writes (captured on the M6,
    /// HANDOVER-hdmi-t8152.md § 2); byte 0 is on/off, byte 6 the pin. PCON
    /// first, then +5V, as FreeBSD does. Returns the SMC's two results.
    static func setHDMIPower(_ smc: SMC, on: Bool) -> (pcon: UInt8?, fiveVolt: UInt8?) {
        let key = SMC.key("pcIO")
        var pcon: [UInt8] = [0x01, 0, 0, 0, 0, 0, 0x14, 0]
        var fiveVolt: [UInt8] = [0x01, 0, 0x80, 0, 0, 0, 0x0f, 0]
        pcon[0] = on ? 1 : 0
        fiveVolt[0] = on ? 1 : 0
        let a = pcon.withUnsafeBytes { smc.write(key: key, bytes: $0) }
        let b = fiveVolt.withUnsafeBytes { smc.write(key: key, bytes: $0) }
        return (a, b)
    }

    // MARK: - takeover

    /// Find a DCP (`/arm-io/dcp` by default, or a DCPEXT) and take over the
    /// RTKit session iBoot left running. The DCP is never started from cold
    /// here: iBoot owns its firmware. `bandwidth` is the display engine's
    /// PMC bandwidth-request register; nil keeps the built-in disp0's.
    static func takeOver(path: StaticString = "/arm-io/dcp", disp: StaticString = "/arm-io/disp0",
                         bandwidth: UInt64? = nil, timeoutMilliseconds: UInt64 = 2000) -> DCP? {
        guard let adt = Platform.adt, let armIO = Platform.armIO else {
            Console.writeLine("dcp: no Apple device tree"); return nil
        }
        guard let node = adt.node(atPath: path) else {
            Console.write("dcp: no "); Console.writeLine(path); return nil
        }
        if let pm = Platform.pmgr, pm.isPowered(adt, node) == false {
            Console.writeLine("dcp: powered down; its registers would hang the machine"); return nil
        }
        guard let asc = ASC.discover(adt, armIO: armIO, node: node) else {
            Console.writeLine("dcp: no mailbox in the device tree"); return nil
        }
        guard asc.isRunning else {
            Console.writeLine("dcp: not running; iBoot owns its firmware, so not starting it"); return nil
        }
        guard let iommu = adt.property(node, "iommu-parent"), let phandle = iommu.u32,
              let (mapper, owner) = adt.nodeAndParent(withPhandle: phandle), let dartNode = owner,
              let dart = DART.from(adt, armIO: armIO, node: dartNode) else {
            Console.writeLine("dcp: no dart-dcp"); return nil
        }
        let stream = Int(adt.property(mapper, "reg")?.u32 ?? 0)
        let vm = adt.property(dartNode, "vm-base")
        let vmBase = (vm?.length == 8 ? vm?.u64 : vm?.u32.map { UInt64($0) }) ?? 0
        // The DCP node's own compatible is `iop,ascwrap-v8` — it carries no
        // SoC name — so detect t8152 from the core (MIDR) and from the display
        // engine's compatible (`disp0,t8152`), not from the DCP node.
        let isT8152 = (AppleSoC.identify(CPU.midr).map { AppleSoC.sameString($0.name, "t8152") } ?? false)
            || (adt.property(node, "compatible")?.containsString("t8152") ?? false)
            || (adt.node(atPath: disp).flatMap { adt.property($0, "compatible")?.containsString("t8152") } ?? false)

        let rtkit = RTKit(asc: asc, name: "dcp", usesDeviceMemory: false)
        rtkit.dart = dart
        rtkit.dartStream = stream
        rtkit.printSyslog = true            // the firmware's own diagnostics
        // AFK blocks (GETBUF) are allocated by RTKit: give it the same base
        // and floor as `allocate`, or they land at IOVA 0, on top of iBoot's
        // firmware mappings.
        rtkit.deviceAddressBase = vmBase
        rtkit.nextDeviceAddress = DCP.iovaFloor
        dart.clearError()
        // A running coprocessor: IOP INIT, then HELLO. t8152 does not want
        // the AP's wake first (FreeBSD hw.apple_dcp_t8152_wake_ap = 0).
        guard rtkit.boot(timeoutMilliseconds: timeoutMilliseconds) else {
            Console.writeLine("dcp: RTKit takeover failed (a second takeover in one boot gets no HELLO)")
            return nil
        }
        // disp0's bandwidth-request register is the only one known for the
        // built-in engine (t8152); a DCPEXT's comes from its caller.
        let bw = bandwidth ?? (isT8152 ? 0x3_0282_0000 : 0)
        let dcp = DCP(rtkit: rtkit, dart: dart, stream: stream, deviceAddressBase: vmBase, isT8152: isT8152,
                      dispPath: disp, bandwidthRequest: bw)
        Console.write("dcp: taken over, dart stream "); Console.writeDecimal(UInt64(stream))
        Console.write(", device addresses | "); Console.writeHex(vmBase, digits: 12); Console.putByte(0x0a)
        return dcp
    }

    // MARK: - memory the DCP can see

    /// A free run of IOVAs in dart-dcp: iBoot's mappings stay where they are.
    func freeIOVA(in d: DART, stream s: Int, bytes: UInt64, from floor: UInt64 = DCP.iovaFloor) -> UInt64? {
        let pages = (bytes + 0x3fff) / 0x4000
        var iova = floor
        while iova + pages * 0x4000 <= Self.iovaLimit {
            var clear = true
            for p in 0..<pages where d.translate(stream: s, iova: iova + p * 0x4000) != nil {
                iova += (p + 1) * 0x4000
                clear = false
                break
            }
            if clear { return iova }
        }
        return nil
    }

    /// Zeroed pages mapped for the DCP; the address it should be told.
    func allocate(bytes: UInt64) -> (physical: UInt64, deviceAddress: UInt64)? {
        let pages = (bytes + 0x3fff) / 0x4000
        guard let physical = PageAllocator.allocate(pages: pages),
              let iova = freeIOVA(in: dart, stream: stream, bytes: bytes),
              dart.map(stream: stream, iova: iova, to: physical, pages: Int(pages)) else { return nil }
        return (physical.raw, iova | deviceAddressBase)
    }

    /// Device registers mapped for the DCP (mapDeviceMemoryWithIndex).
    private func mapRegisters(_ physical: UInt64, bytes: UInt64) -> UInt64? {
        let pages = (bytes + 0x3fff) / 0x4000
        guard let iova = freeIOVA(in: dart, stream: stream, bytes: bytes),
              dart.map(stream: stream, iova: iova, to: PhysicalAddress(physical), pages: Int(pages)) else { return nil }
        return iova | deviceAddressBase
    }

    // MARK: - the IOMFB link

    func startLink() -> Bool {
        if let l = link, l.usable { return true }
        guard let shm = allocate(bytes: IOMFBLayout.size) else {
            Console.writeLine("dcp: no memory for the IOMFB block"); return false
        }
        Console.write("dcp: IOMFB block "); Console.writeHex(shm.physical, digits: 10)
        Console.write(" at dva "); Console.writeHex(shm.deviceAddress, digits: 12); Console.putByte(0x0a)
        rtkit.start(endpoint: IOMFBMessage.endpoint)
        let l = IOMFBLink(port: self, shm: UnsafeMutableRawPointer(bitPattern: UInt(shm.physical))!,
                          deviceAddress: shm.deviceAddress)
        l.traceRaw = tracing
        link = l
        let r = l.start()
        guard r == .ok else { Console.write("dcp: IOMFB link did not come up: "); writeResult(r); return false }
        Console.writeLine("dcp: IOMFB link up")
        return true
    }

    /// A call by method name; `input` is zero-padded to the firmware's size.
    @discardableResult
    func call(_ name: StaticString, input: UnsafeRawBufferPointer = UnsafeRawBufferPointer(start: nil, count: 0),
              output: UnsafeMutableRawBufferPointer = UnsafeMutableRawBufferPointer(start: nil, count: 0),
              within outer: IOMFBCall? = nil) -> IOMFBResult {
        guard let l = link else { return .notReady }
        guard let e = IOMFBTags.entry(UInt8(ascii: "A"), named: name),
              e.inLength <= 0x2000, e.outLength <= 0x100 else {
            Console.write("dcp: "); Console.write(name); Console.writeLine(" is not in this firmware's table")
            return .unknownMethod
        }
        var inBuffer = [UInt8](repeating: 0, count: Int(e.inLength))
        var outBuffer = [UInt8](repeating: 0, count: Int(e.outLength))
        for i in 0..<min(input.count, inBuffer.count) { inBuffer[i] = input[i] }
        let r = inBuffer.withUnsafeBytes { i in
            outBuffer.withUnsafeMutableBytes { o in l.call(tag: e.tag, input: i, output: o, within: outer) }
        }
        if r != .ok { Console.write("dcp: "); Console.write(name); Console.write(": "); writeResult(r) }
        for i in 0..<min(output.count, outBuffer.count) { output[i] = outBuffer[i] }
        return r
    }

    /// start_signal and setPowerState(1): the framebuffer service running,
    /// waiting for a display.
    func startPipeline() -> Bool {
        if pipelineStarted { return true }
        guard startLink() else { return false }
        var out = [UInt8](repeating: 0, count: 4)
        let r = out.withUnsafeMutableBytes { call("start_signal", output: $0) }
        guard r == .ok, out[0] & 1 != 0 else { Console.writeLine("dcp: start_signal refused"); return false }
        var power = [UInt8](repeating: 0, count: 16)
        power[0] = 1
        guard power.withUnsafeBytes({ call("setPowerState", input: $0) }) == .ok else { return false }
        pipelineStarted = true
        Console.writeLine("dcp: IOMFB started")
        return true
    }

    /// The `plug` step: bring up the dptx-port endpoint (0x2a), connect it to
    /// the default downstream port and assert hotplug, so the firmware trains
    /// the link. Run after `startPipeline` (and HDMI power on). The firmware's
    /// training apcalls are answered inside `connect`/`hotplug`. True once
    /// hotplug has been sent; a lit display is confirmed by the IOMFB-side
    /// D575 hotPlug_notify_gated (`plugged`).
    func startDPTX(target: UInt32 = DPTX.targetDefault) -> Bool {
        if dptx == nil { dptx = DCPDPTX(rtkit: rtkit) }
        guard let d = dptx else { return false }
        d.tracing = tracing
        guard d.start() else { Console.writeLine("dcp: dptx endpoint did not come up"); return false }
        guard d.connect(target: target) else { Console.writeLine("dcp: dptx connect failed"); return false }
        return d.hotplug(true)
    }

    // MARK: - IOMFBPort

    func send(_ message: UInt64) -> Bool {
        CPU.dsb()                                   // the record before the doorbell
        return rtkit.send(message, endpoint: IOMFBMessage.endpoint)
    }

    func receive(timeoutMilliseconds: UInt64) -> UInt64? {
        if !iomfbPending.isEmpty { CPU.dmb(); return iomfbPending.removeFirst() }
        let deadline = Timer.now &+ Timer.ticks(milliseconds: timeoutMilliseconds)
        repeat {
            switch rtkit.service() {
            case .application(let m, let ep):
                if ep == IOMFBMessage.endpoint { CPU.dmb(); return m }
                if let e = endpoint(ep) { e.mailbox(m); continue }
                // The dptx-port endpoint (0x2a) shares this mailbox: feed its
                // ring update to the driver and let it answer the firmware's
                // training calls, so an IOMFB wait services both endpoints.
                if ep == DCPDPTX.endpoint, let d = dptx {
                    d.afk.handle(m); d.drain()
                } else if tracing {
                    Console.write("  dcp: ep "); Console.writeHex(UInt64(ep), digits: 2)
                    Console.write(" "); Console.writeHex(m); Console.putByte(0x0a)
                }
            case .failed: return nil
            case .handled: continue
            case .idle: if timeoutMilliseconds == 0 { return nil }
            }
        } while Timer.now < deadline
        return nil
    }

    func trace(_ event: IOMFBEvent) {
        guard tracing else { return }
        switch event {
        case .initReceived(let v):
            Console.write("  iomfb: INIT, link version "); Console.writeHex(UInt64(v), digits: 2); Console.putByte(0x0a)
        case .initAckSent(let a):
            Console.write("  iomfb: INIT_ACK, shm "); Console.writeHex(a, digits: 12); Console.putByte(0x0a)
        case .ready(let h, let a):
            Console.write("  iomfb: READY, hash "); Console.writeHex(UInt64(h), digits: 8)
            if h != IOMFBMessage.linkHash { Console.write(" (27.2 expects 0x30ce96b7)") }
            Console.write(", align "); Console.writeHex(UInt64(a), digits: 2); Console.putByte(0x0a)
        case .apReadySent:
            Console.writeLine("  iomfb: no READY; sent the AP's")
        case .callOut(let tag, let nested):
            Console.write(nested ? "  iomfb:   -> " : "  iomfb: -> "); writeTag(tag); Console.putByte(0x0a)
        case .callIn(let tag, let owner, let s, let nested):
            Console.write(nested ? "  iomfb:   <- " : "  iomfb: <- "); writeTag(tag)
            Console.write(owner == 0 ? " (ap " : " (dcp "); Console.writeDecimal(UInt64(s)); Console.writeLine(")")
        case .malformed(let m):
            Console.write("  iomfb: malformed "); Console.writeHex(m); Console.putByte(0x0a)
        case .ack(let owner, let s, let waiting):
            Console.write("  iomfb: ACK owner "); Console.writeHex(UInt64(owner), digits: 1)
            Console.write(" stream "); Console.writeHex(UInt64(s), digits: 1)
            Console.write(" waiting "); Console.writeDecimal(UInt64(waiting)); Console.putByte(0x0a)
        case .lateAck(let m):
            Console.write("  iomfb: late ACK "); Console.writeHex(m); Console.putByte(0x0a)
        case .noAck(let tag):
            Console.write("  iomfb: no ACK for "); writeTag(tag); Console.writeLine("; link marked broken")
        }
    }

    private func writeTag(_ tag: UInt32) {
        for shift: UInt32 in [24, 16, 8, 0] { Console.putByte(UInt8(truncatingIfNeeded: tag >> shift)) }
        Console.write(" ")
        IOMFBTags.withName(of: tag) { Console.write($0) }
    }

    private func writeResult(_ r: IOMFBResult) {
        switch r {
        case .ok: Console.writeLine("ok")
        case .notReady: Console.writeLine("link not ready")
        case .noSpace: Console.writeLine("record does not fit")
        case .sendFailed: Console.writeLine("mailbox send failed")
        case .timedOut: Console.writeLine("no answer")
        case .unknownMethod: Console.writeLine("unknown method")
        }
    }

    // MARK: - the firmware's calls

    func serve(_ link: IOMFBLink<DCP>, _ call: IOMFBCall) {
        var handled = false
        IOMFBTags.withName(of: call.tag) { name in
            handled = dispatch(name, call)
        }
        if !handled && tracing {
            Console.write("  iomfb:   (zero reply, in "); Console.writeHex(UInt64(call.input.count), digits: 4)
            Console.write(" out "); Console.writeHex(UInt64(call.output.count), digits: 4); Console.writeLine(")")
        }
    }

    private static func equal(_ a: UnsafeBufferPointer<UInt8>, _ b: StaticString) -> Bool {
        b.withUTF8Buffer { s in
            guard s.count == a.count else { return false }
            for i in 0..<s.count where s[i] != a[i] { return false }
            return true
        }
    }

    func u32(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt32 {
        o + 4 <= b.count ? UInt32(littleEndian: b.loadUnaligned(fromByteOffset: o, as: UInt32.self)) : 0
    }
    func put32(_ b: UnsafeMutableRawBufferPointer, _ o: Int, _ v: UInt32) {
        if o + 4 <= b.count { b.storeBytes(of: v.littleEndian, toByteOffset: o, as: UInt32.self) }
    }
    func put64(_ b: UnsafeMutableRawBufferPointer, _ o: Int, _ v: UInt64) {
        if o + 8 <= b.count { b.storeBytes(of: v.littleEndian, toByteOffset: o, as: UInt64.self) }
    }
    private func setBool(_ b: UnsafeMutableRawBufferPointer, _ v: Bool = true) {
        if b.count > 0 { b[0] = v ? 1 : 0 }
    }
    /// Property keys are char[0x40], not always terminated.
    private func writeKey(_ b: UnsafeRawBufferPointer, at o: Int) {
        var i = o
        while i < min(o + 0x40, b.count) && b[i] != 0 { Console.putByte(b[i]); i += 1 }
    }

    /// The callbacks macOS answers on the way to a display, answered the
    /// way the FreeBSD driver did when the M6 lit up. Returns false for one
    /// we leave at the zeroed reply.
    private func dispatch(_ name: UnsafeBufferPointer<UInt8>, _ c: IOMFBCall) -> Bool {
        func `is`(_ s: StaticString) -> Bool { DCP.equal(name, s) }

        // UPPipeAP_H18G / UnifiedPipeline2: yes to everything a pipe needs.
        if `is`("did_boot_signal") || `is`("did_power_on_signal")
            || `is`("create_provider_service") || `is`("create_product_service")
            || `is`("create_PMU_service") || `is`("create_iomfb_service")
            || `is`("match_pmu_service") || `is`("match_backlight_service")
            || `is`("isDFBAllocated") {
            setBool(c.output); return true
        }
        // No panel, no NVRAM, no dark boot, not a simulator.
        if `is`("create_backlight_service") || `is`("create_nvram_service") || `is`("is_dark_boot")
            || `is`("is_waking_from_hibernate") || `is`("detect_fastsim") {
            setBool(c.output, false); return true
        }
        if `is`("rt_bandwidth_setup_ap") {
            if tracing {
                Console.write("  iomfb:   rt_bandwidth in="); Console.writeHex(UInt64(c.input.count), digits: 4)
                Console.write(" -> "); Console.writeHex(bandwidthRequest, digits: 10); Console.putByte(0x0a)
            }
            put64(c.output, 0, bandwidthRequest)
            return true
        }
        if `is`("start_hardware_boot") {
            startHardwareBoot(within: c)
            setBool(c.output); return true
        }
        if `is`("set_number_property") || `is`("set_boolean_property") || `is`("set_string_property")
            || `is`("removeProperty") {
            if tracing { Console.write("  iomfb:   "); writeKey(c.input, at: 0); Console.putByte(0x0a) }
            return true
        }
        if `is`("read_edt_data") {
            if c.output.count > 0x20 { c.output[0x20] = 0 }
            return true
        }
        // The DCPAV dictionaries (timings, colours) arrive in chunks; keep
        // them so the mode can be chosen from them (DCPAVStore -> DCPAVMode).
        if `is`("setDCPAVPropStart") {
            avp.start(length: Int(u32(c.input, 0)))
            setBool(c.output); return true
        }
        if `is`("setDCPAVPropChunk") {
            let n = min(0x1000, c.input.count)
            avp.chunk(UnsafeRawBufferPointer(rebasing: c.input[0..<n]),
                      offset: Int(u32(c.input, 0x1000)), length: Int(u32(c.input, 0x1004)))
            setBool(c.output); return true
        }
        if `is`("setDCPAVPropEnd") {
            avp.end(key: UnsafeRawBufferPointer(rebasing: c.input[0..<min(0x40, c.input.count)]))
            setBool(c.output); return true
        }
        if `is`("map_buf") {
            mapBuf(c); return true
        }
        if `is`("getClockFrequency") {
            put64(c.output, 0, 533_333_328)           // what m1n1 answers on t8103
            return true
        }
        if `is`("get_calendar_time_ms") {
            put64(c.output, 0, Timer.now / max(Timer.ticks(milliseconds: 1), 1))
            return true
        }
        if `is`("mapDeviceMemoryWithIndex") {
            mapDeviceMemory(c); return true
        }
        if `is`("allocate_buffer") {
            // (type, u64 size, flags) -> dva, size, id
            let size = UInt64(u32(c.input, 4)) | UInt64(u32(c.input, 8)) << 32
            let bytes = (size + 0x3fff) & ~0x3fff
            if bytes > 0, bytes <= 256 << 20, let b = allocate(bytes: bytes) {
                buffers.append((b.physical, bytes, b.deviceAddress))
                bufferDispDVA.append(0)
                put64(c.output, 0, b.deviceAddress)
                put64(c.output, 8, bytes)
                put32(c.output, 0x10, UInt32(buffers.count))
            }
            return true
        }
        if `is`("from_id") {
            let id = Int(u32(c.input, 0))
            if id > 0, id <= buffers.count {
                put64(c.output, 0, buffers[id - 1].deviceAddress)
                put64(c.output, 8, buffers[id - 1].size)
                if c.output.count > 0x10 { c.output[0x10] = 1 }
            }
            return true
        }
        if `is`("hotPlug_notify_gated") {
            plugged = c.input.count >= 8 && u32(c.input, 0) == 1 && u32(c.input, 4) == 0
            // in-out: the TiledDisplayInfo goes back unchanged
            for i in 0..<min(c.output.count, max(c.input.count - 8, 0)) { c.output[i] = c.input[8 + i] }
            Console.writeLine(plugged ? "dcp: display plugged" : "dcp: display unplugged")
            return true
        }
        if `is`("powerstate_notify") {
            poweredOn = c.input.count >= 2 && c.input[0] != 0 && c.input[1] != 0
            return true
        }
        if `is`("create_default_fb_surface") { setBool(c.output); return true }
        if `is`("swap_complete_ap_gated") { swapsCompleted += 1; return true }
        return false
    }

    /// D120, nested inside start_signal: the AP's calls in the order of
    /// Hardware boot and late-init calls on the H18G IOMFB pipeline.
    private func startHardwareBoot(within c: IOMFBCall) {
        var o = [UInt8](repeating: 0, count: 0x40)
        func callOut(_ name: StaticString) -> [UInt8] {
            for i in 0..<o.count { o[i] = 0 }
            _ = o.withUnsafeMutableBytes { call(name, output: $0, within: c) }
            return o
        }
        call("set_create_DFB", within: c)
        if callOut("do_create_default_frame_buffer")[0] & 1 != 0 {
            call("get_dfb_compression_info", within: c)
            call("get_dfb_info", within: c)
            call("cif_blending_eco_present", within: c)
        }
        let frame = callOut("get_config_frame_size")
        if frame[0..<4].allSatisfy({ $0 == 0 }) || frame[4..<8].allSatisfy({ $0 == 0 }) {
            let size = callOut("get_display_size")
            _ = size.withUnsafeBytes { call("set_config_frame_size", input: UnsafeRawBufferPointer(rebasing: $0[0..<8]), within: c) }
            call("program_config_frame_size", within: c)
        }
        call("setup_video_limits", within: c)
        let yes: [UInt8] = [1]
        _ = yes.withUnsafeBytes { call("flush_supportsPower", input: $0, within: c) }
        if callOut("apt_supported")[0] & 1 != 0 { call("is_hilo", within: c) }
        _ = yes.withUnsafeBytes { call("late_init_signal", input: $0, within: c) }
        call("setDisplayRefreshProperties", within: c)
    }

    /// D411: (obj, index, flags) -> dva, pa, size, status. The index is into
    /// the display engine's `reg` (disp0 or dispextN), mapped into the DCP's DART.
    private func mapDeviceMemory(_ c: IOMFBCall) {
        let index = Int(u32(c.input, 4))
        guard let adt = Platform.adt, let armIO = Platform.armIO,
              let disp0 = adt.node(atPath: dispPath), let (reg, size) = adt.reg(disp0, index: index) else {
            put32(c.output, 0x18, 1); return
        }
        let physical = adt.resolve(reg, through: armIO)
        guard let dva = mapRegisters(physical, bytes: size) else { put32(c.output, 0x18, 1); return }
        if tracing {
            Console.write("  iomfb:   disp reg "); Console.writeDecimal(UInt64(index)); Console.write(" ")
            Console.writeHex(physical, digits: 10); Console.write("+"); Console.writeHex(size, digits: 6)
            Console.write(" at dva "); Console.writeHex(dva, digits: 12); Console.putByte(0x0a)
        }
        put64(c.output, 0, dva)
        put64(c.output, 8, physical)
        put64(c.output, 0x10, size)
    }
}

// MARK: - the shared mailbox

extension DCP {
    /// The native AFK endpoint on `ep`, if one has been started.
    func endpoint(_ ep: UInt8) -> DCPNativeEndpoint? {
        for e in endpoints where e.afk.endpoint == ep { return e }
        return nil
    }

    /// One mailbox message that is not for whoever is reading: an IOMFB one
    /// is queued for `receive`, an AFK endpoint's goes to its driver, the
    /// rest is traced and dropped.
    func route(_ m: UInt64, _ ep: UInt8) {
        if ep == IOMFBMessage.endpoint { iomfbPending.append(m); return }
        if let e = endpoint(ep) { e.mailbox(m); return }
        if ep == DCPDPTX.endpoint, let d = dptx { d.afk.handle(m); d.drain(); return }
        if tracing {
            Console.write("  dcp: ep "); Console.writeHex(UInt64(ep), digits: 2)
            Console.write(" "); Console.writeHex(m); Console.putByte(0x0a)
        }
    }

    /// Service the mailbox once, routing whatever arrives. False when the
    /// coprocessor has crashed.
    @discardableResult
    func pumpOnce() -> Bool {
        switch rtkit.service() {
        case .application(let m, let ep): route(m, ep)
        case .failed: return false
        case .handled, .idle: break
        }
        return true
    }

    /// Start a native AFK endpoint (or return the one already running). On
    /// ep 0x2a `dptx` answers the link-training calls and `typec` does the
    /// PHY work behind them; both are in place before the first call can
    /// arrive.
    func startEndpoint(_ ep: UInt8, classic: Bool = false, dptx: DPTXPort? = nil, typec: TypeCDP? = nil,
                       dptxPhy: DPTXPhy? = nil,
                       timeoutMilliseconds: UInt64 = 2000) -> DCPNativeEndpoint? {
        if let e = endpoint(ep) { return e }
        let e = DCPNativeEndpoint(rtkit: rtkit, endpoint: ep)
        e.tracing = tracing
        e.classic = classic
        e.dptx = dptx
        e.typec = typec
        e.dptxPhy = dptxPhy
        e.afk.verbose = tracing
        guard e.afk.start(timeoutMilliseconds: timeoutMilliseconds, classic: classic,
                          other: { m, from in route(m, from) }) else {
            Console.write("dcp: ep "); Console.writeHex(UInt64(ep), digits: 2); Console.writeLine(" did not come up")
            return nil
        }
        endpoints.append(e)
        return e
    }

    /// Pump the mailbox until `done()` or the deadline. IOMFB messages that
    /// arrive meanwhile are served too: the firmware may hold a dptx reply
    /// until its IOMFB callback (hotPlug_notify_gated and friends) is answered.
    func pump(until done: () -> Bool, milliseconds: UInt64) -> Bool {
        let deadline = Timer.now &+ Timer.ticks(milliseconds: milliseconds)
        while !done() {
            if Timer.now >= deadline { return false }
            guard pumpOnce() else { return false }
            for e in endpoints { e.drain() }
            if !iomfbPending.isEmpty, let l = link { l.pump() }
        }
        return true
    }

    /// One AP command on a native endpoint's channel. `message` is a DCPAVIPC
    /// message (0x40 header + body, exactly the declared length) and is
    /// replaced by the reply's. Returns the packet status (0 = accepted), nil
    /// on a timeout. IOMFB messages that arrive meanwhile are kept.
    func command(_ e: DCPNativeEndpoint, channel: UInt16, _ message: inout [UInt8],
                 timeoutMilliseconds: UInt64 = 4000) -> UInt32? {
        guard let tag = message.withUnsafeBytes({ e.sendCommand(channel: channel, message: $0) }) else {
            Console.writeLine("dcp: native command did not fit the ring"); return nil
        }
        guard pump(until: { e.hasResponse(tag: tag) }, milliseconds: timeoutMilliseconds) else {
            Console.writeLine("dcp: native command timed out"); return nil
        }
        return message.withUnsafeMutableBytes { e.takeResponse(into: $0) }
    }
}

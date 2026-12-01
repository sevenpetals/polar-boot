// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The monitor's console as a USB serial port: the DWC3 in device mode,
// presenting one CDC-ACM function.
//
// What this replaces is m1n1's proxy for the one thing the dev loop uses it
// for — putting an image in RAM and jumping to it — once m1n1 is gone. The
// monitor's `load`/`chainload` already do that over the UART; with the gadget
// running they do it over the same cable m1n1's proxy used, at USB2 speed.
//
// The reference is m1n1's gadget (`src/usb_dwc3.c`), the one USB2 link known
// to run on the J813 (port 1, `usb-drd0`, the ACIO side clamped). Where this
// differs from it, on purpose:
//
//   * USB reset ends the bulk transfers with their resource index, so a
//     transfer that was in flight across a replug does not wedge the endpoint.
//   * A zero-length packet after a 512-multiple is sent once, not forever.
//   * The remaining length of a completed TRB is masked to its 24 bits.
//   * Three-stage control transfers end with STATUS3, two-stage with STATUS2.
//   * Shutdown clears the event-buffer address, which m1n1 leaves pointing at
//     an IOVA it has just unmapped.
//
// Polled, no interrupts: `service()` runs from `Console.pollByte`, which the
// prompt and `load` spin on, and from `putByte` when a line is complete.
//
// **No console output from inside `service()` goes anywhere but the ring.**
// The console writes into this driver; a log line from the event handler
// re-enters it. `servicing` guards that: while set, bytes are queued and
// nothing is kicked.

import _Volatile

enum USBGadget {
    // MARK: state

    nonisolated(unsafe) private(set) static var active = false
    nonisolated(unsafe) private static var dwc3: UInt64 = 0
    nonisolated(unsafe) private static var portIndex = 0
    nonisolated(unsafe) private static var dart: DART? = nil
    nonisolated(unsafe) private static var stream = 0

    /// One contiguous DMA region, mapped at `iovaBase`, carved as below.
    nonisolated(unsafe) private static var dma = PhysicalAddress(0)
    private static let dmaPages = 6
    private static let iovaBase: UInt64 = 0x4000_0000
    private static let eventOffset: UInt64 = 0x0000       // 256 bytes used
    private static let scratchOffset: UInt64 = 0x4000
    private static let trbOffset: UInt64 = 0x8000         // one TRB per physical endpoint, 64 bytes apart
    private static let ep0OutOffset: UInt64 = 0xc000      // setup packet and OUT data
    private static let ep0InOffset: UInt64 = 0xe000       // IN data
    private static let bulkOutOffset: UInt64 = 0x10000
    private static let bulkInOffset: UInt64 = 0x14000
    private static let bulkTransfer: UInt32 = 0x4000

    // Physical endpoints (see DWC3Layout).
    private static let ep0Out = 0
    private static let ep0In = 1
    private static let notifyIn = DWC3.physical(address: USBDescriptors.notifyEndpoint)   // 3
    private static let bulkOut = DWC3.physical(address: USBDescriptors.bulkOutEndpoint)   // 4
    private static let bulkIn = DWC3.physical(address: USBDescriptors.bulkInEndpoint)     // 5
    private static var functionEndpoints: UInt32 { (1 << UInt32(notifyIn)) | (1 << UInt32(bulkOut)) | (1 << UInt32(bulkIn)) }

    /// Transfer resource index per busy endpoint (bit 31 = busy).
    nonisolated(unsafe) private static var busy: UInt32 = 0
    nonisolated(unsafe) private static var resource = (UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0))

    private enum Control {
        case idle
        case setup                     // a SETUP TRB is queued
        case dataIn(Int)               // waiting to send this many bytes
        case dataInQueued(zlp: Bool)
        case dataOut                   // waiting to receive
        case dataOutQueued
        case status(input: Bool, three: Bool)  // waiting for the host to ask for status
        case statusQueued
    }
    nonisolated(unsafe) private static var control: Control = .idle
    nonisolated(unsafe) private static var lineCoding = USBDescriptors.defaultLineCoding

    nonisolated(unsafe) private static var eventIndex = 0
    nonisolated(unsafe) private static var servicing = false

    nonisolated(unsafe) private(set) static var configured = false
    /// DTR from the host: somebody has the tty open. Output is dropped until
    /// then, so a gadget nobody listens to never holds the boot up.
    nonisolated(unsafe) private(set) static var ready = false
    nonisolated(unsafe) private(set) static var speed: UInt32 = 0xff
    nonisolated(unsafe) private(set) static var resets: UInt64 = 0
    nonisolated(unsafe) private(set) static var received: UInt64 = 0
    nonisolated(unsafe) private(set) static var sent: UInt64 = 0
    nonisolated(unsafe) private(set) static var dropped: UInt64 = 0
    nonisolated(unsafe) private static var zlpPending = false
    nonisolated(unsafe) private static var txBlocked = false

    // The two byte rings between the console and the bulk endpoints. CPU-only.
    private static let ringPages: UInt64 = 4
    private static let ringSize = Int(ringPages * 0x4000)
    nonisolated(unsafe) private static var rx = PhysicalAddress(0)
    nonisolated(unsafe) private static var tx = PhysicalAddress(0)
    nonisolated(unsafe) private static var rxHead = 0, rxTail = 0
    nonisolated(unsafe) private static var txHead = 0, txTail = 0
    private static func used(_ head: Int, _ tail: Int) -> Int { (head - tail + ringSize) % ringSize }
    private static var rxFree: Int { ringSize - 1 - used(rxHead, rxTail) }
    private static var txUsed: Int { used(txHead, txTail) }

    // MARK: registers

    private static func reg32(_ a: UInt64) -> VolatileMappedRegister<UInt32> { .init(unsafeBitPattern: UInt(a)) }
    private static func load32(_ off: UInt64) -> UInt32 { reg32(dwc3 + off).load() }
    private static func store32(_ off: UInt64, _ v: UInt32) { reg32(dwc3 + off).store(v) }
    private static func set32(_ off: UInt64, _ bits: UInt32) { store32(off, load32(off) | bits) }
    private static func clear32(_ off: UInt64, _ bits: UInt32) { store32(off, load32(off) & ~bits) }
    private static func mask32(_ off: UInt64, clear: UInt32, set: UInt32) { store32(off, (load32(off) & ~clear) | set) }
    private static func wait(_ off: UInt64, _ mask: UInt32, set: Bool, microseconds us: UInt64) -> Bool {
        let deadline = Timer.now &+ Timer.ticks(microseconds: us)
        while true {
            if (load32(off) & mask != 0) == set { return true }
            if Timer.now > deadline { return (load32(off) & mask != 0) == set }
        }
    }

    private static func pointer(_ offset: UInt64) -> UnsafeMutablePointer<UInt8> {
        UnsafeMutablePointer<UInt8>(bitPattern: UInt(dma.raw + offset))!
    }

    // MARK: commands

    @discardableResult
    private static func endpointCommand(_ ep: Int, _ cmd: DWC3.EndpointCommand, _ p0: UInt32 = 0,
                                        _ p1: UInt32 = 0, _ p2: UInt32 = 0, extra: UInt32 = 0) -> Bool {
        store32(DWC3.depcmdpar0(ep), p0)
        store32(DWC3.depcmdpar1(ep), p1)
        store32(DWC3.depcmdpar2(ep), p2)
        store32(DWC3.depcmd(ep), cmd.rawValue | extra | DWC3.commandActive)
        guard wait(DWC3.depcmd(ep), DWC3.commandActive, set: false, microseconds: 10_000) else { return false }
        return load32(DWC3.depcmd(ep)) & DWC3.commandStatusBit == 0
    }

    @discardableResult
    private static func genericCommand(_ cmd: DWC3.GenericCommand, _ par: UInt32) -> Bool {
        store32(DWC3.dgcmdpar, par)
        store32(DWC3.dgcmd, cmd.rawValue | DWC3.commandActive)
        guard wait(DWC3.dgcmd, DWC3.commandActive, set: false, microseconds: 10_000) else { return false }
        return load32(DWC3.dgcmd) & DWC3.commandStatusBit == 0
    }

    private static func configure(_ ep: Int, _ type: DWC3.EndpointType, _ maxPacket: UInt16) -> Bool {
        let (p0, p1) = DWC3.endpointConfig(ep: ep, type: type, maxPacket: UInt32(maxPacket))
        return endpointCommand(ep, .setConfig, p0, p1) && endpointCommand(ep, .setTransferResource, 1)
    }

    private static func isBusy(_ ep: Int) -> Bool { busy & (1 << UInt32(ep)) != 0 }

    private static func setResource(_ ep: Int, _ v: UInt8) {
        withUnsafeMutableBytes(of: &resource) { $0[ep] = v }
    }
    private static func resourceIndex(_ ep: Int) -> UInt32 {
        withUnsafeBytes(of: &resource) { UInt32($0[ep]) }
    }

    /// Queue the one TRB an endpoint owns and start it.
    @discardableResult
    private static func start(_ ep: Int, bufferOffset: UInt64, length: UInt32, kind: DWC3.TRB.Kind) -> Bool {
        guard !isBusy(ep) else { return false }
        let trb = DWC3.TRB(buffer: iovaBase + bufferOffset, length: length, kind: kind)
        let slot = UnsafeMutablePointer<UInt32>(bitPattern: UInt(dma.raw + trbOffset + UInt64(ep) * 64))!
        slot[0] = trb.bufferLow; slot[1] = trb.bufferHigh; slot[2] = trb.size; slot[3] = trb.control
        CPU.dsb()
        let at = iovaBase + trbOffset + UInt64(ep) * 64
        guard endpointCommand(ep, .startTransfer, UInt32(truncatingIfNeeded: at >> 32),
                              UInt32(truncatingIfNeeded: at)) else { return false }
        setResource(ep, UInt8((load32(DWC3.depcmd(ep)) >> 16) & 0x7f))
        busy |= 1 << UInt32(ep)
        return true
    }

    private static func trb(_ ep: Int) -> DWC3.TRB {
        let slot = UnsafeMutablePointer<UInt32>(bitPattern: UInt(dma.raw + trbOffset + UInt64(ep) * 64))!
        return DWC3.TRB(bufferLow: slot[0], bufferHigh: slot[1], size: slot[2], control: slot[3])
    }

    private static func endTransfer(_ ep: Int) {
        guard isBusy(ep) else { return }
        // ForceRM (bit 11) with the resource index the start returned.
        endpointCommand(ep, .endTransfer, extra: (resourceIndex(ep) << 16) | (1 << 11))
        busy &= ~(1 << UInt32(ep))
    }

    // MARK: bring-up

    /// Start the gadget on `usb-drd<index>`. Every step says what it did, so
    /// a failure names the step.
    @discardableResult
    static func start(portIndex index: Int) -> Bool {
        guard !active else { Console.writeLine("usb gadget: already running"); return true }
        guard let adt = Platform.adt, let armIO = Platform.armIO else {
            Console.writeLine("usb gadget: no Apple device tree"); return false
        }
        USB.powerFabric()
        guard var port = USB.ports().first(where: { $0.index == index }) else {
            Console.writeLine("usb gadget: no such port"); return false
        }
        Console.write("usb gadget: usb-drd"); Console.writeDecimal(UInt64(index))
        Console.write(" (connector "); Console.writeDecimal(UInt64(port.connector)); Console.writeLine(")")

        // PHY in device mode, pipehandler, dwc3 soft resets, PRTCAPDIR = device.
        if !USB.bringUp(port, host: false, verbose: false) {
            // The USB2 PHY clock hangs off the ATC PHY on t8142, whose
            // microcontroller iBoot may have left asleep. Wake it and retry.
            Console.writeLine("usb gadget: dwc3 soft reset did not clear; waking the ATC PHY")
            _ = ATCPHY.bringUp(port: index, verbose: false)
            port = USB.ports().first(where: { $0.index == index }) ?? port
            guard USB.bringUp(port, host: false, verbose: false) else {
                Console.writeLine("usb gadget: the PHY has no clock; giving up"); return false
            }
        }
        dwc3 = port.dwc3
        portIndex = index
        let id = load32(DWC3.gsnpsid)
        guard id & DWC3.snpsidMask == DWC3.snpsidDWC31 else {
            Console.write("usb gadget: not a DWC3 (GSNPSID "); Console.writeHex(UInt64(id), digits: 8)
            Console.writeLine(")"); return false
        }

        // The IOMMU the tree says the controller is behind.
        guard let phandle = adt.property(port.drd, "iommu-parent")?.u32,
              let (mapper, parent) = adt.nodeAndParent(withPhandle: phandle).map({ ($0.node, $0.parent) }),
              let dartNode = parent, let sid = adt.property(mapper, "reg")?.u32,
              let d = DART.from(adt, armIO: armIO, node: dartNode,
                                regIndex: adt.reg(dartNode, index: 1) != nil ? 1 : 0)
        else { Console.writeLine("usb gadget: no DART for this port"); return false }
        dart = d
        stream = Int(sid)

        guard let region = PageAllocator.allocate(pages: UInt64(dmaPages)),
              let rxPages = PageAllocator.allocate(pages: ringPages),
              let txPages = PageAllocator.allocate(pages: ringPages) else {
            Console.writeLine("usb gadget: out of memory"); return false
        }
        dma = region; rx = rxPages; tx = txPages
        rxHead = 0; rxTail = 0; txHead = 0; txTail = 0
        d.clearError()
        guard d.takeOver(stream: stream),
              d.map(stream: stream, iova: iovaBase, to: dma, pages: dmaPages) else {
            abandon("DART mapping failed"); return false
        }
        Console.write("  dart     "); Console.writeHex(UInt64(d.base), digits: 9)
        Console.write(" stream "); Console.writeDecimal(UInt64(stream))
        Console.write(d.configLocked ? " (locked: firmware tables kept)" : "")
        Console.write("  dma "); Console.writeHex(dma.raw); Console.write(" at iova ")
        Console.writeHex(iovaBase, digits: 8); Console.putByte(0x0a)

        // Device mode, m1n1's order from here on.
        clear32(DWC3.gctl, DWC3.gctlScaleDownMask | DWC3.gctlDisableScramble)
        mask32(DWC3.gctl, clear: DWC3.gctlPortCapMask, set: DWC3.gctlPortCapDevice)
        mask32(DWC3.dcfg, clear: DWC3.dcfgSpeedMask, set: DWC3.dcfgHighSpeed)
        genericCommand(.scratchpadLow, UInt32(truncatingIfNeeded: iovaBase + scratchOffset))
        genericCommand(.scratchpadHigh, UInt32(truncatingIfNeeded: (iovaBase + scratchOffset) >> 32))
        store32(DWC3.gevntadrlo, UInt32(truncatingIfNeeded: iovaBase + eventOffset))
        store32(DWC3.gevntadrhi, UInt32(truncatingIfNeeded: (iovaBase + eventOffset) >> 32))
        store32(DWC3.gevntsiz, DWC3.eventBufferBytes)
        store32(DWC3.gevntcount, 0)
        eventIndex = 0
        store32(DWC3.devten, DWC3.devtenDisconnect | DWC3.devtenReset | DWC3.devtenConnectDone)

        busy = 0
        guard endpointCommand(0, .startConfig),
              configure(ep0Out, .control, USBDescriptors.controlMaxPacket),
              configure(ep0In, .control, USBDescriptors.controlMaxPacket),
              configure(notifyIn, .interrupt, USBDescriptors.interruptMaxPacket),
              configure(bulkIn, .bulk, USBDescriptors.bulkMaxPacket),
              configure(bulkOut, .bulk, USBDescriptors.bulkMaxPacket) else {
            abandon("endpoint configuration refused"); return false
        }
        store32(DWC3.dalepena, 0b11)
        control = .idle
        configured = false; ready = false; zlpPending = false; txBlocked = false; controlZLP = false
        lineCoding = USBDescriptors.defaultLineCoding
        received = 0; sent = 0; dropped = 0; resets = 0; speed = 0xff
        set32(DWC3.dctl, DWC3.dctlRunStop)
        active = true
        Console.writeLine("usb gadget: running; waiting for a host (VID 1209 PID 0001)")
        return true
    }

    /// Undo a start that got as far as allocating: the controller never ran.
    private static func abandon(_ why: StaticString) {
        Console.write("usb gadget: "); Console.writeLine(why)
        store32(DWC3.devten, 0)
        dart?.release(stream: stream)
        PageAllocator.free(dma, pages: UInt64(dmaPages))
        PageAllocator.free(rx, pages: ringPages)
        PageAllocator.free(tx, pages: ringPages)
    }

    /// Stop the controller and give the DART stream back, so whatever runs
    /// next finds a quiet core. Called before every handover.
    static func stop() {
        guard active else { return }
        ready = false; configured = false
        for ep in notifyIn...bulkIn { endTransfer(ep) }     // EP0 is left alone, as m1n1 does
        store32(DWC3.devten, 0)
        store32(DWC3.dalepena, 0)
        clear32(DWC3.dctl, DWC3.dctlRunStop)
        _ = wait(DWC3.dsts, DWC3.dstsHalted, set: true, microseconds: 10_000)
        set32(DWC3.dctl, DWC3.dctlCoreSoftReset)
        _ = wait(DWC3.dctl, DWC3.dctlCoreSoftReset, set: false, microseconds: 100_000)
        store32(DWC3.gevntadrlo, 0)
        store32(DWC3.gevntadrhi, 0)
        store32(DWC3.gevntsiz, 0)
        active = false
        if let d = dart {
            d.unmap(stream: stream, iova: iovaBase, pages: dmaPages)
            d.release(stream: stream)
        }
        PageAllocator.free(dma, pages: UInt64(dmaPages))
        PageAllocator.free(rx, pages: ringPages)
        PageAllocator.free(tx, pages: ringPages)
        Console.writeLine("usb gadget: stopped")
    }

    // MARK: events

    /// Drain the event buffer and move bytes. Cheap when idle: one register read.
    static func service() {
        guard active, !servicing else { return }
        servicing = true
        defer { servicing = false }
        let bytes = load32(DWC3.gevntcount) & 0xffff
        if bytes != 0 {
            CPU.dmb()
            let events = UnsafeMutablePointer<UInt32>(bitPattern: UInt(dma.raw + eventOffset))!
            let slots = Int(DWC3.eventBufferBytes / 4)
            for _ in 0..<Int(bytes / 4) {
                handle(DWC3.decode(events[eventIndex]))
                eventIndex = (eventIndex + 1) % slots
            }
            store32(DWC3.gevntcount, bytes)
        }
        if configured {
            armBulkOut()
            kickBulkIn()
        }
    }

    private static func handle(_ event: DWC3.Event) {
        switch event {
        case .device(.reset): usbReset()
        case .device(.connectDone):
            speed = load32(DWC3.dsts) & DWC3.dstsSpeedMask
            control = .idle
            startSetup()
        case .device(.disconnect):
            configured = false; ready = false
        case .device: break
        case .endpoint(let ep, .transferComplete, _):
            busy &= ~(1 << UInt32(ep))
            if ep <= ep0In { controlComplete(ep) }
            else if ep == bulkOut { bulkOutComplete() }
            else if ep == bulkIn { bulkInComplete() }
        case .endpoint(let ep, .transferNotReady, let status):
            if ep <= ep0In && !isBusy(ep) { controlNotReady(ep, status: status) }
        case .endpoint, .other: break
        }
    }

    private static func usbReset() {
        resets += 1
        for ep in notifyIn...bulkIn { endTransfer(ep); endpointCommand(ep, .clearStall) }
        busy &= ~0b11                              // m1n1 restarts EP0 on connect done
        mask32(DWC3.dcfg, clear: DWC3.dcfgAddressMask, set: 0)
        store32(DWC3.dalepena, 0b11)
        configured = false; ready = false; zlpPending = false
        control = .idle
    }

    // MARK: EP0

    private static func startSetup() {
        if start(ep0Out, bufferOffset: ep0OutOffset, length: 8, kind: .controlSetup) { control = .setup }
    }

    private static func stall() {
        endpointCommand(ep0Out, .setStall)
        busy &= ~0b11
        control = .idle
        startSetup()
    }

    private static func controlComplete(_ ep: Int) {
        switch control {
        case .setup:
            setup(USBSetup(UnsafeRawPointer(pointer(ep0OutOffset))))
        case .dataInQueued(let zlp):
            if zlp { control = .dataIn(0) }          // one more, empty, packet
            else { control = .status(input: false, three: true) }
        case .dataOutQueued:
            withUnsafeMutableBytes(of: &lineCoding) { lc in
                for i in 0..<7 { lc[i] = pointer(ep0OutOffset)[i] }
            }
            control = .status(input: true, three: true)
        case .statusQueued:
            startSetup()
        default:
            stall()
        }
    }

    private static func controlNotReady(_ ep: Int, status: UInt32) {
        switch control {
        case .dataIn(let n) where ep == ep0In:
            if start(ep0In, bufferOffset: ep0InOffset, length: UInt32(n), kind: .controlData) {
                control = .dataInQueued(zlp: controlZLP)
                controlZLP = false
            }
        case .dataOut where ep == ep0Out:
            if start(ep0Out, bufferOffset: ep0OutOffset, length: UInt32(USBDescriptors.controlMaxPacket),
                     kind: .controlData) {
                control = .dataOutQueued
            }
        case .status(let input, let three) where DWC3.notReadyIsStatus(status):
            let target = input ? ep0In : ep0Out
            guard ep == target else { return }
            if start(target, bufferOffset: ep0OutOffset, length: 0,
                     kind: three ? .controlStatus3 : .controlStatus2) {
                control = .statusQueued
            }
        case .idle:
            startSetup()
        default:
            break
        }
    }

    /// Answer IN data from the EP0 buffer, clipped to what the host asked for,
    /// with a trailing zero-length packet when the answer is short and ends on
    /// a packet boundary.
    private static func reply(_ length: Int, _ setup: USBSetup) {
        let n = min(length, Int(setup.length))
        guard n > 0 else { noData(); return }       // wLength 0: no data stage
        control = .dataIn(n)
        controlZLP = n < Int(setup.length) && n % Int(USBDescriptors.controlMaxPacket) == 0
    }
    nonisolated(unsafe) private static var controlZLP = false

    private static func noData() { control = .status(input: true, three: false) }

    private static func setup(_ s: USBSetup) {
        let out = UnsafeMutableBufferPointer(start: pointer(ep0InOffset), count: 0x2000)
        switch (s.type, s.recipient, s.request) {
        case (0, 0, 6):                                   // GET_DESCRIPTOR
            let serial = Platform.adt.flatMap { $0.property($0.root, "serial-number")?.string }
                ?? UnsafeBufferPointer(start: nil, count: 0)
            guard let n = USBDescriptors.descriptor(type: s.descriptorType, index: s.descriptorIndex,
                                                    serial: serial, into: out) else { stall(); return }
            reply(n, s)
        case (0, 0, 5):                                   // SET_ADDRESS
            let a = UInt8(s.value & 0x7f)
            // Written in the setup stage, before status: the controller
            // applies it after the status stage completes (Linux does the same).
            mask32(DWC3.dcfg, clear: DWC3.dcfgAddressMask, set: DWC3.dcfgAddress(a))
            noData()
        case (0, 0, 9):                                   // SET_CONFIGURATION
            switch UInt8(s.value & 0xff) {
            case USBDescriptors.configurationValue:
                set32(DWC3.dalepena, functionEndpoints)
                configured = true
            case 0:
                for ep in notifyIn...bulkIn { endTransfer(ep) }
                clear32(DWC3.dalepena, functionEndpoints)
                configured = false; ready = false
            default: stall(); return
            }
            noData()
        case (0, 0, 8):                                   // GET_CONFIGURATION
            out[0] = configured ? USBDescriptors.configurationValue : 0
            reply(1, s)
        case (0, _, 0):                                   // GET_STATUS
            out[0] = s.recipient == 0 ? 1 : 0; out[1] = 0 // self powered
            reply(2, s)
        case (0, 1, 11):                                  // SET_INTERFACE: alternate 0 only
            if s.value != 0 { stall(); return }
            noData()
        case (0, 1, 10):                                  // GET_INTERFACE
            out[0] = 0
            reply(1, s)
        case (0, 2, 1) where s.value == 0:                // CLEAR_FEATURE(ENDPOINT_HALT)
            let ep = DWC3.physical(address: UInt8(s.index & 0xff))
            if ep > ep0In && ep <= bulkIn { endpointCommand(ep, .clearStall) }
            noData()
        case (1, 1, 0x20):                                // SET_LINE_CODING
            control = .dataOut
        case (1, 1, 0x21):                                // GET_LINE_CODING
            withUnsafeBytes(of: &lineCoding) { lc in for i in 0..<7 { out[i] = lc[i] } }
            reply(7, s)
        case (1, 1, 0x22):                                // SET_CONTROL_LINE_STATE
            ready = s.value & 1 != 0                      // DTR
            if !ready { txBlocked = false }
            noData()
        case (1, 1, 0x23):                                // SEND_BREAK
            noData()
        default:
            stall()
        }
    }

    // MARK: bulk

    private static func armBulkOut() {
        guard configured, !isBusy(bulkOut), rxFree >= Int(bulkTransfer) else { return }
        _ = start(bulkOut, bufferOffset: bulkOutOffset, length: bulkTransfer, kind: .normal)
    }

    private static func bulkOutComplete() {
        let n = Int(bulkTransfer - min(trb(bulkOut).remaining, bulkTransfer))
        let src = pointer(bulkOutOffset)
        let ring = UnsafeMutablePointer<UInt8>(bitPattern: UInt(rx.raw))!
        for i in 0..<min(n, rxFree) {
            ring[rxHead] = src[i]
            rxHead = (rxHead + 1) % ringSize
        }
        received &+= UInt64(n)
        armBulkOut()
    }

    private static func kickBulkIn() {
        guard configured, ready, !isBusy(bulkIn) else { return }
        let n = min(txUsed, Int(bulkTransfer))
        guard n > 0 || zlpPending else { return }
        let dst = pointer(bulkInOffset)
        let ring = UnsafeMutablePointer<UInt8>(bitPattern: UInt(tx.raw))!
        for i in 0..<n { dst[i] = ring[(txTail + i) % ringSize] }
        guard start(bulkIn, bufferOffset: bulkInOffset, length: UInt32(n), kind: .normal) else { return }
        txTail = (txTail + n) % ringSize
        sent &+= UInt64(n)
        zlpPending = n > 0 && n % Int(USBDescriptors.bulkMaxPacket) == 0
    }

    private static func bulkInComplete() {
        txBlocked = false
        kickBulkIn()
    }

    // MARK: the console's side

    /// Queue one byte for the host. Dropped when nobody has the port open, or
    /// when the host stops reading for long enough that waiting would stall
    /// the machine.
    static func putByte(_ b: UInt8) {
        guard active, ready else { return }
        if used(txHead, txTail) == ringSize - 1 {
            if txBlocked || servicing { dropped &+= 1; return }
            let deadline = Timer.now &+ Timer.ticks(milliseconds: 50)
            while used(txHead, txTail) == ringSize - 1 && Timer.now < deadline { service() }
            if used(txHead, txTail) == ringSize - 1 { txBlocked = true; dropped &+= 1; return }
        }
        let ring = UnsafeMutablePointer<UInt8>(bitPattern: UInt(tx.raw))!
        ring[txHead] = b
        txHead = (txHead + 1) % ringSize
        if (b == 0x0a || txUsed >= Int(USBDescriptors.bulkMaxPacket)) && !servicing { service() }
    }

    /// One byte from the host, or nil. Services the controller when the ring
    /// is empty, which is every iteration of an idle prompt.
    static func getByte() -> UInt8? {
        guard active else { return nil }
        if rxHead == rxTail { service() }
        guard rxHead != rxTail else { return nil }
        let ring = UnsafeMutablePointer<UInt8>(bitPattern: UInt(rx.raw))!
        let b = ring[rxTail]
        rxTail = (rxTail + 1) % ringSize
        if !isBusy(bulkOut) && !servicing { servicing = true; armBulkOut(); servicing = false }
        return b
    }

    /// Wait (bounded) until everything queued has left.
    static func flush() {
        guard active, ready else { return }
        let deadline = Timer.now &+ Timer.ticks(milliseconds: 200)
        while (txUsed > 0 || isBusy(bulkIn)) && Timer.now < deadline { service() }
    }

    // MARK: status

    static func describe() {
        guard active else { Console.writeLine("usb gadget: not running"); return }
        Console.write("usb gadget: usb-drd"); Console.writeDecimal(UInt64(portIndex))
        Console.write(configured ? "  configured" : "  not configured")
        Console.write(ready ? "  port open (DTR)" : "  port closed")
        Console.write("  speed ")
        switch speed {
        case 0: Console.write("high")
        case 1: Console.write("full")
        case 0xff: Console.write("-")
        default: Console.writeDecimal(UInt64(speed))
        }
        Console.write("  address "); Console.writeDecimal(UInt64((load32(DWC3.dcfg) & DWC3.dcfgAddressMask) >> 3))
        Console.putByte(0x0a)
        Console.write("  resets "); Console.writeDecimal(resets)
        Console.write("  rx "); Console.writeDecimal(received)
        Console.write("  tx "); Console.writeDecimal(sent)
        Console.write("  dropped "); Console.writeDecimal(dropped)
        Console.write("  dsts "); Console.writeHex(UInt64(load32(DWC3.dsts)), digits: 8)
        if let d = dart {
            let e = d.error
            if e.raw & (1 << 31) != 0 {
                Console.write("  DART ERROR "); Console.writeHex(UInt64(e.raw), digits: 8)
                Console.write(" at "); Console.writeHex(e.address)
            }
        }
        Console.putByte(0x0a)
    }
}

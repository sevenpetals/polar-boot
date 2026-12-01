// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// RTKit: the protocol Apple's coprocessors run on top of their mailbox.
// Boot is a conversation — the coprocessor says hello, lists its endpoints,
// asks for whatever buffers it needs, and only then reports itself powered.
// Sequence and field layouts follow m1n1's src/rtkit.c.
//
// Buffers come in three flavours. This implements the one SMC uses: the
// coprocessor owns them in its own SRAM and tells us where they are, so we
// allocate nothing and answer nothing. Devices behind a DART hand out IOVAs
// instead, which is the hole marked below for SIO.

final class RTKit {
    let asc: ASC
    let name: StaticString
    /// SRAM devices provide their own buffers; anything else would need a
    /// DART or SART to back them.
    let usesDeviceMemory: Bool
    var verbose: Bool

    private(set) var endpoints: [UInt8] = []
    private(set) var iopPower: UInt64 = RTKitPower.off.rawValue
    private(set) var apPower: UInt64 = RTKitPower.off.rawValue
    private(set) var version: UInt64 = 0
    private(set) var crashed = false
    /// Buffers the coprocessor pointed us at, in the order it asked.
    private(set) var buffers: [(endpoint: UInt8, address: UInt64, size: UInt64)] = []

    /// Set for a coprocessor that reaches memory through an IOMMU: we
    /// allocate its buffers and hand back device addresses.
    var dart: DART? = nil
    var dartStream: Int = 0
    /// OR-ed into every address the coprocessor is told about
    /// (`asc-dram-mask` on the mailbox node's child), zero when absent.
    var deviceAddressBase: UInt64 = 0
    /// Bump allocator over the DART's address space, from its `vm-base`.
    var nextDeviceAddress: UInt64 = 0
    /// Print the coprocessor's own syslog (`fw: [context] message`), as m1n1's
    /// RTKIT_SYSLOG does. Its diagnostics name what it is waiting for.
    var printSyslog = false
    private var syslogCount: UInt32 = 0
    private var syslogEntrySize: UInt32 = 0

    /// Entry `index` of the syslog buffer: {u32 hdr, u32 unk, char context[24],
    /// char msg[size]}, stride size + 32 (m1n1 rtkit.c struct syslog_log).
    private func printSyslogEntry(index: UInt32) {
        guard syslogEntrySize > 0, index < max(syslogCount, 1),
              let b = buffers.first(where: { $0.endpoint == RTKitEndpoint.syslog }) else { return }
        let stride = UInt64(syslogEntrySize) + 32
        let entry = b.address + stride * UInt64(index)
        guard entry + stride <= b.address + b.size else { return }
        var o: UInt64 = 0
        while o < stride { CPU.Cache.cleanInvalidate(entry + o); o += 64 }
        CPU.dsb()
        guard let p = UnsafePointer<UInt8>(bitPattern: UInt(entry)) else { return }
        Console.write("fw: [")
        var i = 8
        while i < 32 && p[i] != 0 { Console.putByte(p[i]); i += 1 }
        Console.write("] ")
        i = 32
        while i < Int(stride) && p[i] != 0 && p[i] != 0x0a { Console.putByte(p[i] >= 0x20 && p[i] < 0x7f ? p[i] : 0x2e); i += 1 }
        Console.putByte(0x0a)
    }

    init(asc: ASC, name: StaticString, usesDeviceMemory: Bool, verbose: Bool = true) {
        self.asc = asc
        self.name = name
        self.usesDeviceMemory = usesDeviceMemory
        self.verbose = verbose
    }

    private func log(_ s: StaticString) {
        guard verbose else { return }
        Console.write("  "); Console.write(name); Console.write(": "); Console.writeLine(s)
    }

    @discardableResult
    func send(_ message: UInt64, endpoint: UInt8) -> Bool {
        asc.send(message, endpoint: endpoint)
    }

    // MARK: - firmware

    /// Map the firmware the boot loader left in memory so a coprocessor
    /// whose CPU has never run can fetch it. The device tree describes it in
    /// 32-byte entries: physical address, device address, a remap hint we
    /// ignore, and a size. Returns how many segments were mapped.
    @discardableResult
    func mapFirmware(_ adt: ADT, nub: ADT.Node) -> Int {
        guard let dart = dart, let ranges = adt.property(nub, "segment-ranges") else { return 0 }
        let count = ranges.length / 32
        var mapped = 0
        for i in 0..<count {
            guard let physical = ranges.u64(at: i * 4),
                  let deviceAddress = ranges.u64(at: i * 4 + 1),
                  let remapped = ranges.u64(at: i * 4 + 2),
                  let size = ranges.u32(at: i * 8 + 6), size > 0 else { continue }
            let pages = (UInt64(size) + 0x3fff) / 0x4000
            // A segment is reachable at two device addresses: the one the
            // entry leads with, and the one the firmware was linked at. Miss
            // the second and the coprocessor faults the moment it touches
            // its own data.
            for address in [deviceAddress, remapped] where address == deviceAddress || address != 0 {
                guard dart.map(stream: dartStream, iova: address,
                               to: PhysicalAddress(physical), pages: Int(pages)) else {
                    log("could not map a firmware segment"); return mapped
                }
                if verbose {
                    Console.write("  "); Console.write(name); Console.write(": firmware ")
                    Console.writeHex(physical, digits: 10)
                    Console.write(" -> iova "); Console.writeHex(address, digits: 8)
                    Console.write(" size "); Console.writeHex(UInt64(size), digits: 6); Console.putByte(0x0a)
                }
            }
            mapped += 1
        }
        return mapped
    }

    // MARK: - boot

    func boot(timeoutMilliseconds: UInt64 = 1000, externallyStarted: Bool = false) -> Bool {
        // A coprocessor that was already running is asleep at worst, and the
        // power message is what wakes it. One starting from cold sends HELLO
        // by itself, and a message arriving before its firmware is ready is
        // at best ignored.
        //
        // `externallyStarted` is for a core whose CPU we released ourselves
        // because its wrapper is not ASC's control register — the ATC PHY's
        // mxwrap-acio start (`IDLE_CTRL`/`CPU_CTRL`) is done by ATCPHY before
        // calling this. Such a core is genuinely cold, so wait for HELLO and
        // never touch `asc.start()` (its `0x44` is the PHY's CPU_STATUS).
        let coldStart = externallyStarted || !asc.isRunning
        if !externallyStarted { asc.start() }
        if !coldStart {
            guard send(RTKitProtocol.setIOPPower(.initializing), endpoint: RTKitEndpoint.management) else {
                log("could not send the wakeup message"); return false
            }
        } else {
            log("cold start: waiting for the firmware to announce itself")
        }

        guard let hello = asc.receive(timeoutMilliseconds: timeoutMilliseconds) else {
            log("no HELLO"); return false
        }
        guard hello.endpoint == RTKitEndpoint.management,
              RTKitProtocol.type(of: hello.message) == RTKitProtocol.hello else {
            log("expected HELLO"); return false
        }
        let (minVersion, maxVersion) = RTKitProtocol.helloVersions(hello.message)
        guard let agreed = RTKitProtocol.agreedVersion(min: minVersion, max: maxVersion) else {
            log("no common protocol version"); return false
        }
        version = agreed
        if verbose {
            Console.write("  "); Console.write(name); Console.write(": version ")
            Console.writeDecimal(agreed); Console.putByte(0x0a)
        }
        guard send(RTKitProtocol.helloAck(version: agreed), endpoint: RTKitEndpoint.management) else {
            log("could not acknowledge HELLO"); return false
        }
        if coldStart {
            guard send(RTKitProtocol.setIOPPower(.initializing), endpoint: RTKitEndpoint.management) else {
                log("could not ask it to power up"); return false
            }
        }

        // The endpoint map arrives in chunks of 32, each acknowledged.
        var seenDebug = false, seenCrashlog = false, seenSyslog = false
        var seenIOReport = false, seenOSLog = false
        var done = false
        while !done {
            guard let m = asc.receive(timeoutMilliseconds: timeoutMilliseconds),
                  m.endpoint == RTKitEndpoint.management,
                  RTKitProtocol.type(of: m.message) == RTKitProtocol.endpointMap else {
                log("no endpoint map"); return false
            }
            let bitmap = RTKitProtocol.epmapBitmap(m.message)
            let base = RTKitProtocol.epmapBase(m.message)
            for bit in 0..<32 where bitmap & (1 << UInt32(bit)) != 0 {
                let ep = UInt8(truncatingIfNeeded: base * 32 + UInt64(bit))
                endpoints.append(ep)
                switch ep {
                case RTKitEndpoint.debug: seenDebug = true
                case RTKitEndpoint.crashlog: seenCrashlog = true
                case RTKitEndpoint.syslog: seenSyslog = true
                case RTKitEndpoint.ioreport: seenIOReport = true
                case RTKitEndpoint.oslog: seenOSLog = true
                default: break
                }
            }
            done = RTKitProtocol.epmapIsLast(m.message)
            guard send(RTKitProtocol.epmapReply(base: base, last: done),
                       endpoint: RTKitEndpoint.management) else {
                log("could not acknowledge the endpoint map"); return false
            }
        }

        // Same order m1n1 uses; the coprocessor answers with buffer requests.
        if seenDebug { start(endpoint: RTKitEndpoint.debug) }
        if seenCrashlog { start(endpoint: RTKitEndpoint.crashlog) }
        if seenSyslog { start(endpoint: RTKitEndpoint.syslog) }
        if seenIOReport { start(endpoint: RTKitEndpoint.ioreport) }
        if seenOSLog { start(endpoint: RTKitEndpoint.oslog) }

        let deadline = Timer.now &+ Timer.ticks(milliseconds: timeoutMilliseconds * 5)
        while iopPower != RTKitPower.on.rawValue {
            if Timer.now > deadline { log("timed out waiting for the coprocessor to power up"); return false }
            if case .failed = service() { return false }
        }

        // This is what turns the syslog on.
        guard send(RTKitProtocol.setAPPower(.on), endpoint: RTKitEndpoint.management) else {
            log("could not send our own power state"); return false
        }
        return true
    }

    @discardableResult
    func start(endpoint: UInt8) -> Bool {
        send(RTKitProtocol.startEndpoint(endpoint), endpoint: RTKitEndpoint.management)
    }

    // MARK: - receive

    enum Serviced {
        case idle                          // nothing waiting
        case handled                       // a system message was dealt with
        case application(UInt64, UInt8)    // for the device's own endpoint
        case failed
    }

    /// Take one message off the mailbox, handling anything that belongs to
    /// RTKit itself and handing the rest back.
    func service() -> Serviced {
        guard !crashed, let m = asc.receive() else { return crashed ? .failed : .idle }
        if m.endpoint >= RTKitEndpoint.firstApplication { return .application(m.message, m.endpoint) }

        let type = RTKitProtocol.type(of: m.message)
        switch m.endpoint {
        case RTKitEndpoint.management:
            switch type {
            case RTKitProtocol.iopPowerStateAck: iopPower = RTKitProtocol.powerState(m.message)
            case RTKitProtocol.apPowerState: apPower = RTKitProtocol.powerState(m.message)
            default: break
            }
        case RTKitEndpoint.syslog:
            switch type {
            case RTKitProtocol.bufferRequest:
                if !handleBufferRequest(m.message, endpoint: m.endpoint) { return .failed }
            case RTKitProtocol.syslogInit:
                syslogCount = UInt32(truncatingIfNeeded: m.message & 0xffff)
                syslogEntrySize = UInt32(truncatingIfNeeded: (m.message >> 24) & 0xffff)
            case RTKitProtocol.syslogLog:
                if printSyslog { printSyslogEntry(index: UInt32(truncatingIfNeeded: m.message & 0xff)) }
                send(m.message, endpoint: m.endpoint)          // an echo is the ack
            default: break
            }
        case RTKitEndpoint.crashlog:
            if type == RTKitProtocol.bufferRequest {
                if !buffers.isEmpty, buffers.contains(where: { $0.endpoint == RTKitEndpoint.crashlog }) {
                    // A second request for this buffer means it crashed.
                    log("the coprocessor crashed")
                    crashed = true
                    return .failed
                }
                if !handleBufferRequest(m.message, endpoint: m.endpoint) { return .failed }
            }
        case RTKitEndpoint.ioreport:
            switch type {
            case RTKitProtocol.bufferRequest:
                if !handleBufferRequest(m.message, endpoint: m.endpoint) { return .failed }
            case 0x8, 0xc:
                send(m.message, endpoint: m.endpoint)          // undocumented, but must be acked
            default: break
            }
        default:
            break
        }
        return .handled
    }

    /// Drain system messages until one is for the device, or we run dry.
    func receive(timeoutMilliseconds: UInt64) -> (message: UInt64, endpoint: UInt8)? {
        let deadline = Timer.now &+ Timer.ticks(milliseconds: timeoutMilliseconds)
        while Timer.now < deadline {
            switch service() {
            case .application(let message, let endpoint): return (message, endpoint)
            case .failed: return nil
            case .handled, .idle: continue
            }
        }
        return nil
    }

    private func handleBufferRequest(_ message: UInt64, endpoint: UInt8) -> Bool {
        let pages = RTKitProtocol.bufferRequestPages(message)
        let address = RTKitProtocol.bufferRequestAddress(message)
        if usesDeviceMemory {
            guard address != 0 else { log("expected the coprocessor to provide the buffer"); return false }
            buffers.append((endpoint, address, pages << 12))
            return true
        }
        guard address != 0 else {
            // The coprocessor wants us to find the memory. Give it pages and
            // a window into them through its IOMMU.
            guard let deviceAddress = allocateBuffer(pages4k: pages, endpoint: endpoint) else {
                log("could not provide a buffer"); return false
            }
            return send(RTKitProtocol.bufferReply(pages: pages, address: deviceAddress),
                        endpoint: endpoint)
        }
        // Already placed by the firmware: translate it so we can read it.
        if let dart = dart,
           let physical = dart.translate(stream: dartStream, iova: address & ~deviceAddressBase) {
            buffers.append((endpoint, physical.raw, pages << 12))
        } else {
            buffers.append((endpoint, address, pages << 12))
        }
        return true
    }

    /// Pages the coprocessor can reach, mapped through its IOMMU. Used both
    /// for the buffers it asks for during boot and for anything an endpoint
    /// needs afterwards.
    func allocateDeviceBuffer(bytes: UInt64) -> (deviceAddress: UInt64, physical: PhysicalAddress)? {
        guard let dart = dart else { return nil }
        let pages = (bytes + 0x3fff) / 0x4000
        guard pages > 0, let physical = PageAllocator.allocate(pages: pages) else { return nil }
        let iova = skipMapped(dart, pages: pages)
        guard dart.map(stream: dartStream, iova: iova, to: physical, pages: Int(pages)) else { return nil }
        nextDeviceAddress &+= pages * 0x4000
        return (iova | deviceAddressBase, physical)
    }

    /// Move the bump pointer past anything already mapped: a coprocessor
    /// iBoot started (a DCP) has its own pages in the same address space, and
    /// mapping over one kills its firmware a few messages later. A bounded
    /// scan; on a fresh space it costs one walk per page.
    private func skipMapped(_ dart: DART, pages: UInt64) -> UInt64 {
        var iova = nextDeviceAddress
        var tries = 0
        while tries < 0x4000 {
            var clear = true
            for p in 0..<pages where dart.translate(stream: dartStream, iova: iova + p * 0x4000) != nil {
                iova += (p + 1) * 0x4000
                clear = false
                break
            }
            if clear { break }
            tries += 1
        }
        nextDeviceAddress = iova
        return iova
    }

    /// Back a request with real pages and map them for the device. Requests
    /// come in 4 KB units but the IOMMU works in 16 KB pages.
    private func allocateBuffer(pages4k: UInt64, endpoint: UInt8) -> UInt64? {
        guard let dart = dart else { return nil }
        let bytes = pages4k << 12
        let pages = (bytes + 0x3fff) / 0x4000
        guard pages > 0, let physical = PageAllocator.allocate(pages: pages) else { return nil }
        let iova = skipMapped(dart, pages: pages)
        guard dart.map(stream: dartStream, iova: iova, to: physical, pages: Int(pages)) else { return nil }
        nextDeviceAddress &+= pages * 0x4000
        buffers.append((endpoint, physical.raw, pages * 0x4000))
        if verbose {
            Console.write("  "); Console.write(name); Console.write(": buffer for ep ")
            Console.writeHex(UInt64(endpoint), digits: 2)
            Console.write(" at iova "); Console.writeHex(iova | deviceAddressBase, digits: 10)
            Console.write(" -> "); Console.writeHex(physical.raw, digits: 10); Console.putByte(0x0a)
        }
        return iova | deviceAddressBase
    }

    func describe() {
        Console.write("  version    "); Console.writeDecimal(version)
        Console.write(", iop power "); Console.writeHex(iopPower, digits: 4)
        Console.write(", ap power "); Console.writeHex(apPower, digits: 4); Console.putByte(0x0a)
        Console.write("  endpoints ")
        for ep in endpoints { Console.write(" "); Console.writeHex(UInt64(ep), digits: 2) }
        Console.putByte(0x0a)
        for b in buffers {
            Console.write("  buffer     ep "); Console.writeHex(UInt64(b.endpoint), digits: 2)
            Console.write(" at "); Console.writeHex(b.address, digits: 10)
            Console.write(" size "); Console.writeHex(b.size, digits: 6); Console.putByte(0x0a)
        }
    }
}

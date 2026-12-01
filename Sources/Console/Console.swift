// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Console output. Heap-free: everything goes through StaticString /
// UnsafeBufferPointer so this works before any allocator exists.

protocol ConsoleBackend {
    func setup()
    func putByte(_ b: UInt8)
    func getByte() -> UInt8?
    func flush()
}

/// Runtime-selected backend without existentials (Embedded Swift).
enum ConsoleDevice {
    case none
    case pl011(PL011)
    case s5l(S5LUART)

    func setup() {
        switch self {
        case .none: break
        case .pl011(let u): u.setup()
        case .s5l(let u): u.setup()
        }
    }
    func putByte(_ b: UInt8) {
        switch self {
        case .none: break
        case .pl011(let u): u.putByte(b)
        case .s5l(let u): u.putByte(b)
        }
    }
    func getByte() -> UInt8? {
        switch self {
        case .none: return nil
        case .pl011(let u): return u.getByte()
        case .s5l(let u): return u.getByte()
        }
    }
    func flush() {
        switch self {
        case .none: break
        case .pl011(let u): u.flush()
        case .s5l(let u): u.flush()
        }
    }
}

/// Bytes the interrupt handler pulled out of the UART ahead of the reader.
/// Single core, one producer in the handler and one consumer in the monitor,
/// so plain indices are enough.
enum ConsoleReceiveQueue {
    static let capacity = 256
    nonisolated(unsafe) static var storage: UnsafeMutablePointer<UInt8>? = nil
    nonisolated(unsafe) static var head: Int = 0
    nonisolated(unsafe) static var tail: Int = 0
    nonisolated(unsafe) static var dropped: UInt64 = 0
    /// Bytes the handler put here, as opposed to ones the reader polled out
    /// of the UART itself: the difference is whether interrupts really work.
    nonisolated(unsafe) static var received: UInt64 = 0

    static func initialize() {
        if storage == nil, let p = PageAllocator.allocate() {
            storage = UnsafeMutablePointer<UInt8>(bitPattern: UInt(p.raw))
        }
    }
    static var isEmpty: Bool { head == tail }
    static func push(_ b: UInt8) {
        guard let s = storage else { return }
        let next = (head + 1) % capacity
        if next == tail { dropped += 1; return }
        s[head] = b
        head = next
        received += 1
    }
    static func pop() -> UInt8? {
        guard let s = storage, head != tail else { return nil }
        let b = s[tail]
        tail = (tail + 1) % capacity
        return b
    }
}

enum Console {
    nonisolated(unsafe) static var backend: ConsoleDevice = .none
    /// Apple wires the debug cable to one of two UARTs depending on the
    /// machine and the cable, and which one is on the desk is not something
    /// the image can know. m1n1 answers this by printing to both; so do we.
    nonisolated(unsafe) static var secondary: DockChannelUART? = nil
    /// Set once the UART raises interrupts: reads come from the queue.
    nonisolated(unsafe) static var receiveInterrupts = false

    /// Pick the UART the platform found (defaults to QEMU's PL011).
    static func setup() {
        switch Platform.uartKind {
        case .pl011: backend = .pl011(PL011(base: Platform.uartBase))
        case .s5l: backend = .s5l(S5LUART(base: Platform.uartBase))
        case .none: backend = .none
        }
        backend.setup()
        if let base = Platform.dockChannelBase {
            let dock = DockChannelUART(base: base)
            dock.setup()
            secondary = dock
        }
    }

    // MARK: - the log a payload can read

    /// Where `LogBuffer` carved the ring, once somebody has pointed us at it.
    /// Everything written to the console goes here too, so a booted payload can
    /// read the log of the thing that booted it — which is otherwise gone the
    /// moment the handover succeeds.
    nonisolated(unsafe) private static var log: UnsafeMutablePointer<UInt8>? = nil
    nonisolated(unsafe) private static var logSize = 0
    nonisolated(unsafe) private static var logAt = 0

    /// The carved region is inside the window the MMU mapped at boot — we only
    /// shrink what we *report* as usable, never what is mapped — so a plain
    /// pointer reaches it.
    static func attachLog(at address: UInt64, size: UInt64) {
        guard size > 0, let p = UnsafeMutablePointer<UInt8>(bitPattern: UInt(address)) else { return }
        for i in 0..<Int(size) { p[i] = 0 }
        log = p
        logSize = Int(size)
        logAt = 0
    }

    static func putByte(_ b: UInt8) {
        // The splash's frame stepper rides on the console: every stage of the
        // boot prints, so this is the one place that is visited continuously.
        #if SPLASH_ANIMATION
        SplashAnimation.tick()
        #endif
        if b == UInt8(ascii: "\n") {
            backend.putByte(UInt8(ascii: "\r"))
            secondary?.putByte(UInt8(ascii: "\r"))
            if USBGadget.active { USBGadget.putByte(UInt8(ascii: "\r")) }
        }
        backend.putByte(b)
        secondary?.putByte(b)
        // The third cable: the USB gadget, when `usb gadget` started one.
        if USBGadget.active { USBGadget.putByte(b) }
        // And the screen, once a display path has lit a surface.
        if FramebufferConsole.active { FramebufferConsole.putByte(b) }
        // The ring keeps the tail, which is the part anybody reads. No CR: what
        // is stored is text, not a terminal session.
        if let log, logSize > 0 {
            log[logAt] = b
            logAt += 1
            if logAt == logSize { logAt = 0 }
        }
    }

    static func write(_ s: StaticString) {
        s.withUTF8Buffer { buf in
            for b in buf { putByte(b) }
        }
    }

    static func write(_ buf: UnsafeBufferPointer<UInt8>) {
        for b in buf { putByte(b) }
    }

    /// Straight to the wire, with no newline translation. `putByte` puts a
    /// CR before every LF, which is right for a console and fatal for a
    /// payload: one byte in 256 of any binary is 0x0a.
    static func writeRaw(_ buf: UnsafeBufferPointer<UInt8>) {
        for b in buf {
            backend.putByte(b)
            secondary?.putByte(b)
            if USBGadget.active { USBGadget.putByte(b) }
        }
    }

    static func writeLine(_ s: StaticString) {
        write(s)
        putByte(UInt8(ascii: "\n"))
    }

    /// 0x + fixed-width hex.
    /// `digits` is a minimum width, never a truncation: a value that needs
    /// more nibbles gets them. A 40-bit RAM address printed with `digits: 10`
    /// on the J813 (RAM from 0x10000000000) used to lose its top nibble, and
    /// a driver that parsed it read MMIO instead of the framebuffer.
    static func writeHex(_ v: UInt64, digits: Int = 16, prefix: Bool = true) {
        if prefix { write("0x") }
        var needed = 1
        while needed < 16, (v >> UInt64(needed * 4)) != 0 { needed += 1 }
        var shift = (max(digits, needed) - 1) * 4
        while shift >= 0 {
            let nib = UInt8((v >> UInt64(shift)) & 0xf)
            putByte(nib < 10 ? UInt8(ascii: "0") + nib : UInt8(ascii: "a") + nib - 10)
            shift -= 4
        }
    }

    static func writeDecimal(_ v: UInt64) {
        if v == 0 { putByte(UInt8(ascii: "0")); return }
        var tmp: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                  UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
            (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
        var n = v
        var count = 0
        withUnsafeMutableBytes(of: &tmp) { raw in
            while n > 0 {
                raw[count] = UInt8(ascii: "0") + UInt8(n % 10)
                n /= 10
                count += 1
            }
            while count > 0 {
                count -= 1
                putByte(raw[count])
            }
        }
    }

    static func flush() {
        backend.flush()
        USBGadget.flush()
    }

    /// Blocking read of one byte. Pure spin: on QEMU TCG a WFE here parks the
    /// vCPU with no event to wake it, and the UART is polled anyway.
    static func getByte() -> UInt8 {
        while true {
            if let b = pollByte() { return b }
            // An idle prompt prints nothing, so without this the splash's
            // daemon freezes the moment the boot succeeds — which from the
            // front of a machine with no cable looks exactly like a hang.
            #if SPLASH_ANIMATION
            SplashAnimation.tick()
            #endif
        }
    }
    static func pollByte() -> UInt8? {
        if let b = ConsoleReceiveQueue.pop() { return b }
        // Polling stays on even with the receive interrupt enabled. It means
        // the FIFO rarely reaches the threshold that would raise one, so the
        // counters mostly stay at zero — but a console that only works if
        // the interrupt does is a console that can strand the machine.
        if let b = backend.getByte() { return b }
        // Whoever is typing is on one cable or another. The gadget's poll also
        // services its controller, which is how a USB host gets answered.
        if let b = secondary?.getByte() { return b }
        return USBGadget.active ? USBGadget.getByte() : nil
    }

    /// Called from the interrupt handler: move everything the UART has into
    /// the queue and clear the condition, so the interrupt does not re-fire.
    static func drainReceive() {
        while let b = backend.getByte() { ConsoleReceiveQueue.push(b) }
        if case .s5l(let uart) = backend { uart.clearReceiveStatus() }
    }

    /// UART registers for diagnostics; zeros when the backend has none.
    static var uartRegisters: (UInt32, UInt32, UInt32) {
        if case .s5l(let uart) = backend { return uart.registers }
        return (0, 0, 0)
    }

    /// Change the debug cable's line rate. Only the s5l UART has a divisor —
    /// the dockchannel has none and QEMU's PL011 ignores the wire speed — so
    /// this returns false everywhere else, leaving those consoles alone.
    @discardableResult
    static func setBaud(_ rate: UInt32) -> Bool {
        guard case .s5l(let uart) = backend else { return false }
        uart.setBaud(rate)
        return true
    }

    /// Turn the receive interrupt on or off, wiring the controller as needed.
    @discardableResult
    static func setReceiveInterrupts(_ on: Bool) -> Bool {
        guard case .s5l(let uart) = backend, let aic = Platform.aic, let irq = Platform.uartIRQ else { return false }
        ConsoleReceiveQueue.initialize()
        if on {
            uart.enableReceiveInterrupt(true)
            aic.enable(irq)
        } else {
            aic.disable(irq)
            uart.enableReceiveInterrupt(false)
        }
        receiveInterrupts = on
        return true
    }
}

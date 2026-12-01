// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Interrupt plumbing. The vectors hand IRQ and FIQ here instead of dumping
// registers; what is behind them differs per platform:
//
//   QEMU virt   a GICv3, timer as a private peripheral interrupt
//   Apple       the generic timer is wired straight to FIQ, no controller
//               involved (device interrupts will need the AIC, later)

enum InterruptController {
    case none
    case gicv3(GICv3)
    case aic(AIC)
}

enum Interrupts {
    nonisolated(unsafe) static var controller: InterruptController = .none
    nonisolated(unsafe) static var irqCount: UInt64 = 0
    nonisolated(unsafe) static var fiqCount: UInt64 = 0
    nonisolated(unsafe) static var timerTicks: UInt64 = 0
    nonisolated(unsafe) static var spurious: UInt64 = 0
    nonisolated(unsafe) static var unexpected: UInt64 = 0
    nonisolated(unsafe) static var uartInterrupts: UInt64 = 0
    /// Reload in ticks for the periodic timer; 0 leaves it one-shot.
    nonisolated(unsafe) static var timerInterval: UInt64 = 0

    static var controllerName: StaticString {
        switch controller {
        case .none: return "none (interrupts go straight to the CPU)"
        case .gicv3: return "GICv3"
        case .aic(let aic):
            switch aic.version {
            case .v1: return "Apple AIC v1"
            case .v2: return "Apple AIC v2"
            case .v3: return "Apple AIC v3"
            }
        }
    }

    /// Bring up whatever controller the platform description offers.
    static func initialize() {
        Timer.stop()                    // a loader may hand us an armed one
        if CPU.currentEL == .el2 {
            // Route physical IRQ and FIQ to EL2. Without IMO/FMO a group 1
            // interrupt is meant for a guest at EL1 and is never signalled
            // to us, even though we are the ones executing. (With TGE set,
            // as m1n1 leaves it on Apple, they already read as 1.)
            SysReg.hcrEL2 = SysReg.hcrEL2 | (1 << 4) | (1 << 3)
            CPU.isb()
        }
        if let apple = Platform.aic {
            // Apple: device interrupts through the AIC, but the timer is
            // wired straight to FIQ and needs nothing here. A v2 controller
            // has a global enable, which iBoot normally leaves set.
            apple.enableController()
            controller = .aic(apple)
        } else if let fdt = Platform.dtb, let gic = GICv3.discover(fdt) {
            gic.initialize()
            controller = .gicv3(gic)
        } else {
            controller = .none
        }
    }

    static func enableCPU() { cpu_irq_enable() }
    static func disableCPU() { cpu_irq_disable() }

    /// Start a periodic timer tick at `hz`, or stop it when hz is 0.
    static func startTimer(hz: UInt64) {
        guard hz > 0 else {
            timerInterval = 0
            Timer.stop()
            if case .gicv3(let gic) = controller { gic.disable(Timer.interruptID) }
            return
        }
        timerInterval = Timer.frequency / hz
        if case .gicv3(let gic) = controller { gic.enable(Timer.interruptID) }
        Timer.arm(after: timerInterval)
        enableCPU()
    }

    /// Called from the exception handler for vectors 1/5/9/13 (IRQ) and
    /// 2/6/10/14 (FIQ).
    static func handle(vector: UInt64) {
        let isFIQ = vector % 4 == 2
        if isFIQ { fiqCount += 1 } else { irqCount += 1 }

        switch controller {
        case .gicv3(let gic):
            let intid = gic.acknowledge()
            if intid == 1023 { spurious += 1; return }
            if intid == Timer.interruptID { serviceTimer() } else { unexpected += 1 }
            gic.endOfInterrupt(intid)
        case .aic(let aic):
            if isFIQ {
                // The generic timer is hardwired to FIQ on these machines.
                if Timer.isPending { serviceTimer() } else { unexpected += 1 }
                return
            }
            var guardCount = 0
            while true {
                let event = aic.nextEvent()
                if event.isEmpty { break }
                guardCount += 1
                if event.isHardware, event.number == Platform.uartIRQ {
                    uartInterrupts += 1
                    Console.drainReceive()
                    // A software-raised interrupt latches until cleared; a
                    // real device ignores this.
                    aic.clearSoftware(event.number)
                    aic.unmask(event.number)
                } else {
                    unexpected += 1
                    // Nothing here knows this source; leave it masked rather
                    // than take it again immediately.
                }
                if guardCount > 64 { break }
            }
        case .none:
            // Nothing to ask: the only source we arm is the timer.
            if Timer.isPending { serviceTimer() } else { unexpected += 1 }
        }
    }

    private static func serviceTimer() {
        timerTicks += 1
        if timerInterval > 0 { Timer.arm(after: timerInterval) } else { Timer.stop() }
    }

    /// Raise the console IRQ through the controller in software and wait a
    /// moment: proof that the path from AIC to our handler works, whatever
    /// the device is doing.
    static func selfTest() {
        guard case .aic(let aic) = controller, let irq = Platform.uartIRQ else {
            Console.writeLine("irq test: only implemented for the AIC")
            return
        }
        guard aic.canAcknowledge else {
            Console.writeLine("irq test: the event register's offset is not in the device tree (aic-iack-offset); an interrupt could be raised but never acknowledged")
            return
        }
        let before = uartInterrupts + unexpected
        aic.clearSoftware(irq)
        aic.enable(irq)
        enableCPU()
        aic.trigger(irq)
        let deadline = Timer.now &+ Timer.ticks(milliseconds: 50)
        while Timer.now < deadline && uartInterrupts + unexpected == before {}
        aic.clearSoftware(irq)
        let delivered = uartInterrupts + unexpected - before
        Console.write("irq test: "); Console.writeDecimal(delivered)
        Console.writeLine(delivered > 0 ? " interrupt delivered" : " interrupts delivered (nothing arrived)")
    }

    static func dump() {
        Console.write("  controller = "); Console.writeLine(controllerName)
        Console.write("  timer      = ")
        if timerInterval > 0 {
            Console.writeDecimal(Timer.frequency / timerInterval); Console.write(" Hz, INTID ")
            Console.writeDecimal(UInt64(Timer.interruptID))
        } else {
            Console.write("off")
        }
        Console.putByte(0x0a)
        Console.write("  timer ctl  = "); Console.writeHex(Timer.control, digits: 2)
        Console.write(Timer.isPending ? "  (condition met)" : ""); Console.putByte(0x0a)
        Console.write("  ticks      = "); Console.writeDecimal(timerTicks); Console.putByte(0x0a)
        Console.write("  irq / fiq  = "); Console.writeDecimal(irqCount)
        Console.write(" / "); Console.writeDecimal(fiqCount); Console.putByte(0x0a)
        if case .aic(let aic) = controller {
            aic.describe()
            Console.write("  uart irq   = ")
            if Console.receiveInterrupts {
                Console.writeDecimal(uartInterrupts); Console.write(" interrupts, ")
                Console.writeDecimal(ConsoleReceiveQueue.received); Console.write(" bytes, ")
                Console.writeDecimal(ConsoleReceiveQueue.dropped); Console.write(" dropped")
            } else {
                Console.write("off")
            }
            Console.putByte(0x0a)
            let (ucon, utrstat, ufstat) = Console.uartRegisters
            Console.write("  uart regs  = UCON "); Console.writeHex(UInt64(ucon), digits: 4)
            Console.write(" UTRSTAT "); Console.writeHex(UInt64(utrstat), digits: 4)
            Console.write(" UFSTAT "); Console.writeHex(UInt64(ufstat), digits: 4); Console.putByte(0x0a)
        }
        Console.write("  spurious   = "); Console.writeDecimal(spurious)
        Console.write(", unexpected "); Console.writeDecimal(unexpected); Console.putByte(0x0a)
        Console.write("  CNTFRQ     = "); Console.writeDecimal(Timer.frequency); Console.writeLine(" Hz")
    }
}

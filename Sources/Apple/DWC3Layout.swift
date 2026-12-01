// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// The DWC3's device-mode shape, without the DWC3: register offsets, the
// endpoint-command encodings, the TRB and event words and the setup packet.
// Pure arithmetic, so the host tests can pin it against the numbers m1n1's
// `src/usb_dwc3.c` runs with — `USBGadget.swift` is the part that touches the
// controller and cannot be built on the host.
//
// **Endpoint numbering.** Everything the controller counts — `DALEPENA` bits,
// `DEPCMD(n)`, `DEPCFG.EP_NUMBER`, the endpoint field of an event — is the
// *physical* endpoint, `(usb endpoint number << 1) | direction-in`. USB
// address 0x81 is physical endpoint 3, 0x02 is 4, 0x82 is 5.

enum DWC3 {
    // MARK: registers (offsets into usb-drd reg[0])

    static let gctl: UInt64 = 0xc110
    static let gsnpsid: UInt64 = 0xc120
    static let gusb2phycfg: UInt64 = 0xc200
    static let gusb3pipectl: UInt64 = 0xc2c0
    static let gevntadrlo: UInt64 = 0xc400       // event buffer 0
    static let gevntadrhi: UInt64 = 0xc404
    static let gevntsiz: UInt64 = 0xc408
    static let gevntcount: UInt64 = 0xc40c
    static let dcfg: UInt64 = 0xc700
    static let dctl: UInt64 = 0xc704
    static let devten: UInt64 = 0xc708
    static let dsts: UInt64 = 0xc70c
    static let dgcmdpar: UInt64 = 0xc710
    static let dgcmd: UInt64 = 0xc714
    static let dalepena: UInt64 = 0xc720

    /// `DEPCMDPAR2`, `PAR1`, `PAR0` and `DEPCMD` for a physical endpoint.
    static func depcmdpar2(_ ep: Int) -> UInt64 { 0xc800 + UInt64(ep) * 0x10 }
    static func depcmdpar1(_ ep: Int) -> UInt64 { 0xc804 + UInt64(ep) * 0x10 }
    static func depcmdpar0(_ ep: Int) -> UInt64 { 0xc808 + UInt64(ep) * 0x10 }
    static func depcmd(_ ep: Int) -> UInt64 { 0xc80c + UInt64(ep) * 0x10 }

    /// The core ID's upper half on every DWC3 m1n1 accepts ("31" = USB 3.1).
    static let snpsidMask: UInt32 = 0xffff_0000
    static let snpsidDWC31: UInt32 = 0x3331_0000

    static let gctlPortCapMask: UInt32 = 3 << 12
    static let gctlPortCapDevice: UInt32 = 2 << 12
    static let gctlCoreSoftReset: UInt32 = 1 << 11
    static let gctlScaleDownMask: UInt32 = 3 << 4
    static let gctlDisableScramble: UInt32 = 1 << 3
    static let phySoftReset: UInt32 = 1 << 31

    static let dcfgSpeedMask: UInt32 = 7
    static let dcfgHighSpeed: UInt32 = 0
    static let dcfgAddressMask: UInt32 = 0x7f << 3
    static func dcfgAddress(_ a: UInt8) -> UInt32 { UInt32(a & 0x7f) << 3 }

    static let dctlRunStop: UInt32 = 1 << 31
    static let dctlCoreSoftReset: UInt32 = 1 << 30

    static let dstsSpeedMask: UInt32 = 7
    static let dstsHalted: UInt32 = 1 << 22

    /// Device events asked for: disconnect, USB reset, connect done.
    static let devtenDisconnect: UInt32 = 1 << 0
    static let devtenReset: UInt32 = 1 << 1
    static let devtenConnectDone: UInt32 = 1 << 2

    /// Event buffer 0 holds this many bytes: 64 four-byte events.
    static let eventBufferBytes: UInt32 = 256

    // MARK: commands

    static let commandActive: UInt32 = 1 << 10
    static let commandStatusBit: UInt32 = 1 << 15

    enum EndpointCommand: UInt32 {
        case setConfig = 0x01            // DEPCFG
        case setTransferResource = 0x02  // DEPXFERCFG
        case setStall = 0x04
        case clearStall = 0x05
        case startTransfer = 0x06
        case endTransfer = 0x08
        case startConfig = 0x09          // DEPSTARTCFG
    }

    enum GenericCommand: UInt32 {
        case scratchpadLow = 0x04
        case scratchpadHigh = 0x05
    }

    enum EndpointType: UInt32 {
        case control = 0, isochronous = 1, bulk = 2, interrupt = 3
    }

    /// `DEPCFG` parameters 0 and 1 for a physical endpoint, as m1n1 builds
    /// them: type and max packet in PAR0 plus a FIFO number for anything but
    /// control; XferComplete and XferNotReady events and the endpoint number
    /// in PAR1. The FIFO number is the *physical* index, masked to four bits —
    /// Linux uses `phys >> 1` for IN endpoints; m1n1's value is what runs on
    /// these machines, so it is kept.
    static func endpointConfig(ep: Int, type: EndpointType, maxPacket: UInt32) -> (UInt32, UInt32) {
        var p0 = (type.rawValue << 1) | (maxPacket << 3)
        if type != .control { p0 |= UInt32(ep & 0xf) << 17 }
        let p1 = (1 << 8) | (1 << 10) | (UInt32(ep & 0x1f) << 25)
        return (p0, p1)
    }

    // MARK: TRB

    /// One transfer request block: four little-endian words.
    struct TRB: Equatable {
        var bufferLow: UInt32
        var bufferHigh: UInt32
        var size: UInt32
        var control: UInt32

        static let hwo: UInt32 = 1 << 0          // the controller owns it
        static let last: UInt32 = 1 << 1
        static let chain: UInt32 = 1 << 2
        static let ispImi: UInt32 = 1 << 10
        static let ioc: UInt32 = 1 << 11
        static let lengthMask: UInt32 = 0x00ff_ffff

        enum Kind: UInt32 {
            case normal = 1, controlSetup = 2, controlStatus2 = 3, controlStatus3 = 4, controlData = 5
        }

        /// A single-TRB transfer, the only shape the gadget queues.
        init(buffer: UInt64, length: UInt32, kind: Kind) {
            bufferLow = UInt32(truncatingIfNeeded: buffer)
            bufferHigh = UInt32(truncatingIfNeeded: buffer >> 32)
            size = length & Self.lengthMask
            control = Self.hwo | Self.last | Self.ispImi | (kind.rawValue << 4)
        }

        init(bufferLow: UInt32, bufferHigh: UInt32, size: UInt32, control: UInt32) {
            self.bufferLow = bufferLow; self.bufferHigh = bufferHigh
            self.size = size; self.control = control
        }

        /// After completion `size` holds what was *not* transferred. Its top
        /// byte is TRB status and PCM1, so the count is masked (m1n1 is not).
        var remaining: UInt32 { size & Self.lengthMask }
    }

    // MARK: events

    enum Event: Equatable {
        case endpoint(ep: Int, kind: EndpointEvent, status: UInt32)
        case device(DeviceEvent)
        case other(UInt32)
    }

    enum EndpointEvent: UInt32 {
        case transferComplete = 1, transferInProgress = 2, transferNotReady = 3
        case streamEvent = 6, commandComplete = 7
        case unknown = 0xff
    }

    enum DeviceEvent: UInt32 {
        case disconnect = 0, reset = 1, connectDone = 2, linkStatusChange = 3, wakeup = 4
        case hibernation = 5, suspend = 6, startOfFrame = 7, erraticError = 9
        case commandComplete = 10, overflow = 11
        case unknown = 0xff
    }

    /// Bit 0 clear: an endpoint event, [5:1] the physical endpoint, [9:6] the
    /// event, [15:12] status. Bit 0 set with [7:1] zero: a device event, the
    /// type in [11:8].
    static func decode(_ w: UInt32) -> Event {
        if w & 1 == 0 {
            let ep = Int((w >> 1) & 0x1f)
            let kind = EndpointEvent(rawValue: (w >> 6) & 0xf) ?? .unknown
            return .endpoint(ep: ep, kind: kind, status: (w >> 12) & 0xf)
        }
        if (w >> 1) & 0x7f == 0 {
            return .device(DeviceEvent(rawValue: (w >> 8) & 0xf) ?? .unknown)
        }
        return .other(w)
    }

    /// XferNotReady on a control endpoint: status bit 1 set means the host
    /// wants the status stage, clear means the data stage.
    static func notReadyIsStatus(_ status: UInt32) -> Bool { status & 2 != 0 }

    // MARK: endpoints

    static func physical(address: UInt8) -> Int { Int(address & 0x0f) << 1 | Int(address >> 7) }
}

/// The eight bytes of a control request.
struct USBSetup: Equatable {
    let requestType: UInt8
    let request: UInt8
    let value: UInt16
    let index: UInt16
    let length: UInt16

    init(_ b: UnsafeRawPointer) {
        requestType = b.load(fromByteOffset: 0, as: UInt8.self)
        request = b.load(fromByteOffset: 1, as: UInt8.self)
        value = UInt16(b.load(fromByteOffset: 2, as: UInt8.self)) | UInt16(b.load(fromByteOffset: 3, as: UInt8.self)) << 8
        index = UInt16(b.load(fromByteOffset: 4, as: UInt8.self)) | UInt16(b.load(fromByteOffset: 5, as: UInt8.self)) << 8
        length = UInt16(b.load(fromByteOffset: 6, as: UInt8.self)) | UInt16(b.load(fromByteOffset: 7, as: UInt8.self)) << 8
    }

    var deviceToHost: Bool { requestType & 0x80 != 0 }
    /// 0 standard, 1 class, 2 vendor.
    var type: UInt8 { (requestType >> 5) & 3 }
    /// 0 device, 1 interface, 2 endpoint.
    var recipient: UInt8 { requestType & 0x1f }
    var descriptorType: UInt8 { UInt8(value >> 8) }
    var descriptorIndex: UInt8 { UInt8(value & 0xff) }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// What the gadget tells a host it is: one CDC-ACM serial port, high speed.
//
// Shaped after m1n1's gadget (`src/usb_dwc3.c`) with three deliberate
// differences:
//
//   * **One function, not two.** m1n1 carries a second ACM for its
//     hypervisor's virtual UART; the monitor has one console.
//   * **The full CDC functional set** — IAD, Header, Call Management, ACM and
//     Union. m1n1 sends a Union alone, which Linux and macOS forgive and
//     Windows' usbser does not.
//   * **Not m1n1's identity.** m1n1 is 1209:316d with the machine's serial
//     number, which macOS turns into `/dev/cu.usbmodem<serial>1` — the name the
//     rig uses to decide whether m1n1 is alive. Ours prefixes the serial with
//     `PB` and uses a pid.codes test PID, so the two can never be mistaken for
//     each other by `Tools/hardware_test.py` or by a human.
//
// Pure: the host tests pin every byte.

enum USBDescriptors {
    static let vendorID: UInt16 = 0x1209          // pid.codes
    static let productID: UInt16 = 0x0001         // pid.codes test PID
    static let deviceRelease: UInt16 = 0x0100
    static let controlMaxPacket: UInt16 = 64
    static let bulkMaxPacket: UInt16 = 512
    static let interruptMaxPacket: UInt16 = 64

    /// USB addresses of the three function endpoints.
    static let notifyEndpoint: UInt8 = 0x81
    static let bulkOutEndpoint: UInt8 = 0x02
    static let bulkInEndpoint: UInt8 = 0x82

    static let configurationValue: UInt8 = 1
    static let serialPrefix: StaticString = "PB"

    enum DescriptorType: UInt8 {
        case device = 1, configuration = 2, string = 3, interface = 4, endpoint = 5
        case deviceQualifier = 6, interfaceAssociation = 11
    }

    /// 115200 8N1: what a host reads before it has set anything. The bytes
    /// mean nothing to a USB link — they are stored and handed back.
    static let defaultLineCoding: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
        (0x00, 0xc2, 0x01, 0x00, 0x00, 0x00, 0x08)

    /// Write the descriptor a GET_DESCRIPTOR asks for into `out` and return
    /// its full length (the caller clips to wLength). nil for one we do not
    /// have, which the caller answers with a stall. `serial` is the ADT's
    /// serial number as ASCII; empty is allowed.
    static func descriptor(type: UInt8, index: UInt8, serial: UnsafeBufferPointer<UInt8>,
                           into out: UnsafeMutableBufferPointer<UInt8>) -> Int? {
        var w = Writer(out)
        switch DescriptorType(rawValue: type) {
        case .device:
            w.bytes(18, DescriptorType.device.rawValue)
            w.u16(0x0200)                         // bcdUSB 2.0
            w.bytes(0xef, 0x02, 0x01)             // misc / common / IAD
            w.byte(UInt8(controlMaxPacket))
            w.u16(vendorID); w.u16(productID); w.u16(deviceRelease)
            w.bytes(1, 2, 3)                      // manufacturer, product, serial
            w.byte(1)                             // one configuration
        case .deviceQualifier:
            w.bytes(10, DescriptorType.deviceQualifier.rawValue)
            w.u16(0x0200)
            w.bytes(0xef, 0x02, 0x01)
            w.byte(UInt8(controlMaxPacket))
            w.bytes(0, 0)                         // no other-speed configuration
        case .configuration:
            guard index == 0 else { return nil }
            configuration(&w)
        case .string:
            switch index {
            case 0: w.bytes(4, DescriptorType.string.rawValue, 0x09, 0x04)   // en-US
            case 1: string(&w, "polar-boot")
            case 2: string(&w, "polar-boot console")
            case 3: serialString(&w, serial)
            default: return nil
            }
        default:
            return nil
        }
        return w.overflowed ? nil : w.count
    }

    static let configurationLength = 75

    private static func configuration(_ w: inout Writer) {
        w.bytes(9, DescriptorType.configuration.rawValue)
        w.u16(UInt16(configurationLength))
        w.bytes(2, configurationValue, 0)         // two interfaces, value, no string
        w.bytes(0xc0, 50)                         // self powered, 100 mA
        // Interface association: interfaces 0..1 are one CDC function.
        w.bytes(8, DescriptorType.interfaceAssociation.rawValue, 0, 2, 0x02, 0x02, 0x00, 0)
        // Communication interface 0: ACM, one notification endpoint.
        w.bytes(9, DescriptorType.interface.rawValue, 0, 0, 1, 0x02, 0x02, 0x00, 0)
        w.bytes(5, 0x24, 0x00); w.u16(0x0110)     // Header, CDC 1.10
        w.bytes(5, 0x24, 0x01, 0x00, 1)           // Call Management: none, data on IF1
        w.bytes(4, 0x24, 0x02, 0x02)              // ACM: line coding + control line state
        w.bytes(5, 0x24, 0x06, 0, 1)              // Union: master 0, slave 1
        endpoint(&w, notifyEndpoint, .interrupt, interruptMaxPacket, interval: 10)
        // Data interface 1: the two bulk pipes.
        w.bytes(9, DescriptorType.interface.rawValue, 1, 0, 2, 0x0a, 0x00, 0x00, 0)
        endpoint(&w, bulkOutEndpoint, .bulk, bulkMaxPacket, interval: 0)
        endpoint(&w, bulkInEndpoint, .bulk, bulkMaxPacket, interval: 0)
    }

    private static func endpoint(_ w: inout Writer, _ address: UInt8, _ type: DWC3.EndpointType,
                                 _ maxPacket: UInt16, interval: UInt8) {
        w.bytes(7, DescriptorType.endpoint.rawValue, address, UInt8(type.rawValue))
        w.u16(maxPacket)
        w.byte(interval)
    }

    /// UTF-16LE of an ASCII literal.
    private static func string(_ w: inout Writer, _ s: StaticString) {
        let n = s.utf8CodeUnitCount
        w.bytes(UInt8(2 + 2 * n), DescriptorType.string.rawValue)
        for i in 0..<n { w.byte(s.utf8Start[i]); w.byte(0) }
    }

    /// `PB` + the machine's serial, or `PB-0` without one. Only ASCII
    /// letters and digits are kept: macOS builds the tty name from it.
    private static func serialString(_ w: inout Writer, _ serial: UnsafeBufferPointer<UInt8>) {
        var kept = 0
        for c in serial where isAlphanumeric(c) { kept += 1 }
        kept = min(kept, 60)
        let prefix = serialPrefix.utf8CodeUnitCount
        let chars = prefix + (kept == 0 ? 2 : kept)
        w.bytes(UInt8(2 + 2 * chars), DescriptorType.string.rawValue)
        for i in 0..<prefix { w.byte(serialPrefix.utf8Start[i]); w.byte(0) }
        if kept == 0 { w.bytes(UInt8(ascii: "-"), 0, UInt8(ascii: "0"), 0); return }
        var written = 0
        for c in serial where isAlphanumeric(c) && written < kept {
            w.byte(c); w.byte(0); written += 1
        }
    }

    private static func isAlphanumeric(_ c: UInt8) -> Bool {
        (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a)
    }

    /// Bounds-checked append. An overflow is remembered, not trapped: the
    /// caller turns it into a stall rather than a fault.
    private struct Writer {
        let out: UnsafeMutableBufferPointer<UInt8>
        var count = 0
        var overflowed = false
        init(_ out: UnsafeMutableBufferPointer<UInt8>) { self.out = out }

        mutating func byte(_ b: UInt8) {
            guard count < out.count else { overflowed = true; return }
            out[count] = b
            count += 1
        }
        /// Up to nine bytes. Not variadic: that would build an array, which
        /// is a heap allocation per descriptor in Embedded Swift.
        mutating func bytes(_ a: UInt8, _ b: UInt8, _ c: UInt8? = nil, _ d: UInt8? = nil,
                            _ e: UInt8? = nil, _ f: UInt8? = nil, _ g: UInt8? = nil,
                            _ h: UInt8? = nil, _ i: UInt8? = nil) {
            byte(a); byte(b)
            if let c { byte(c) }; if let d { byte(d) }; if let e { byte(e) }
            if let f { byte(f) }; if let g { byte(g) }; if let h { byte(h) }; if let i { byte(i) }
        }
        mutating func u16(_ v: UInt16) { byte(UInt8(v & 0xff)); byte(UInt8(v >> 8)) }
    }
}

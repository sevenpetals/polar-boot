// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// RTKit message encoding. Apple's coprocessors all speak this over their
// mailbox: one 64-bit word plus an endpoint number. Pure bit arithmetic, so
// the host unit tests cover it. Layout follows m1n1's src/rtkit.c.

enum RTKitEndpoint {
    static let management: UInt8 = 0
    static let crashlog: UInt8 = 1
    static let syslog: UInt8 = 2
    static let debug: UInt8 = 3
    static let ioreport: UInt8 = 4
    static let oslog: UInt8 = 8
    /// Endpoints at or above this belong to the device, not to RTKit itself.
    static let firstApplication: UInt8 = 0x20
}

enum RTKitPower: UInt64 {
    case off = 0x00
    case quiesced = 0x10
    case on = 0x20
    case initializing = 0x220
}

enum RTKitProtocol {
    // Every management message carries its type in bits 59:52.
    static let typeShift: UInt64 = 52
    static let typeMask: UInt64 = 0xff

    static func type(of message: UInt64) -> UInt8 { UInt8((message >> typeShift) & typeMask) }
    static func message(type: UInt8, _ payload: UInt64 = 0) -> UInt64 {
        (UInt64(type) & typeMask) << typeShift | payload
    }

    // Management message types.
    static let hello: UInt8 = 1
    static let helloAck: UInt8 = 2
    static let startEndpoint: UInt8 = 5
    static let iopPowerState: UInt8 = 6
    static let iopPowerStateAck: UInt8 = 7
    static let endpointMap: UInt8 = 8
    static let apPowerState: UInt8 = 0xb
    // System endpoint message types.
    static let bufferRequest: UInt8 = 1
    static let syslogLog: UInt8 = 5
    static let syslogInit: UInt8 = 8

    static let minimumVersion: UInt64 = 11
    static let maximumVersion: UInt64 = 12

    // MARK: - hello

    static func helloVersions(_ message: UInt64) -> (min: UInt64, max: UInt64) {
        (message & 0xffff, (message >> 16) & 0xffff)
    }
    /// Answer a HELLO by naming one version in both halves.
    static func helloAck(version: UInt64) -> UInt64 {
        message(type: helloAck, (version & 0xffff) | (version & 0xffff) << 16)
    }
    /// Highest version both sides support, or nil when the ranges miss.
    static func agreedVersion(min: UInt64, max: UInt64) -> UInt64? {
        guard min <= maximumVersion, max >= minimumVersion else { return nil }
        return max < maximumVersion ? max : maximumVersion
    }

    // MARK: - power

    static func powerState(_ message: UInt64) -> UInt64 { message & 0xffff }
    static func setIOPPower(_ state: RTKitPower) -> UInt64 {
        message(type: iopPowerState, state.rawValue & 0xffff)
    }
    static func setAPPower(_ state: RTKitPower) -> UInt64 {
        message(type: apPowerState, state.rawValue & 0xffff)
    }

    // MARK: - endpoint map

    static let epmapDone: UInt64 = 1 << 51
    static let epmapReplyMore: UInt64 = 1 << 0

    static func epmapBitmap(_ message: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: message) }
    static func epmapBase(_ message: UInt64) -> UInt64 { (message >> 32) & 0x7 }
    static func epmapIsLast(_ message: UInt64) -> Bool { message & epmapDone != 0 }

    static func epmapReply(base: UInt64, last: Bool) -> UInt64 {
        var v = message(type: endpointMap, (base & 0x7) << 32)
        v |= last ? epmapDone : epmapReplyMore
        return v
    }

    static func startEndpoint(_ endpoint: UInt8) -> UInt64 {
        message(type: startEndpoint, UInt64(endpoint) << 32 | (1 << 1))
    }

    // MARK: - buffer requests

    /// Size is given in 4 KB pages; the address is an IOVA, or zero when the
    /// coprocessor wants the host to provide the memory.
    static func bufferRequestPages(_ message: UInt64) -> UInt64 { (message >> 44) & 0xff }
    static func bufferRequestAddress(_ message: UInt64) -> UInt64 { message & 0x3ff_ffff_ffff }
    static func bufferReply(pages: UInt64, address: UInt64) -> UInt64 {
        message(type: bufferRequest, (pages & 0xff) << 44 | (address & 0x3ff_ffff_ffff))
    }
}

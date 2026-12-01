// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Where a coprocessor's mailbox is. Two shapes:
//
// - Up to ascwrap-v6 (t8103 v4, t8142 v6): m1n1's src/asc.c layout, the
//   mailbox 0x8000 past the CPU control block, with CTRL words at
//   0x110/0x114 and the queues at 0x800/0x830.
// - ascwrap-v8 (t8152): a 128-byte "message box" block, laid out the same
//   whether it sits in the shared PostOffice (DCP, ANS, SIO, GPU) or in the
//   coprocessor's own aperture (SMC). On v8 ASC wraps the mailbox base is built as
//
//     base  = reg[2] + (msgbox-using-alias ? 0 : 0x10000)
//     block = base + (aperture + 2 * msgbox-mailbox-num) * 0x80
//     aperture = msgbox-using-postoffice ? 0 : 1
//
//   The block: RX d0/d1 at 0x00/0x08, TX d0/d1 at 0x10/0x18 (the second
//   write commits), status at 0x20 — [3:0] messages waiting, [11:8] TX
//   slots free, [19:16] depth; 0x00080800 idle. No control, enable or
//   doorbell register. Verified live on the M6 for the SMC (0x30c710080),
//   the DCP (0x316020500) and ANS (0x316010300). On v8 ASC + 0x8000 is *not* a
//   mailbox: only +0x8048 is meaningful (idle bits).

enum ASCLayout {
    // v8 message-box block
    static let blockSize: UInt64 = 0x80
    static let receive0: UInt = 0x00
    static let receive1: UInt = 0x08
    static let transmit0: UInt = 0x10
    static let transmit1: UInt = 0x18
    static let status: UInt = 0x20

    static func waiting(_ status: UInt32) -> UInt32 { status & 0xf }
    static func transmitFree(_ status: UInt32) -> UInt32 { (status >> 8) & 0xf }
    static func depth(_ status: UInt32) -> UInt32 { (status >> 16) & 0xf }

    /// The block of a v8 coprocessor, from its `reg[2]` (resolved) and the
    /// three `msgbox-*` properties, all absent on the SMC.
    static func messageBox(reg2: UInt64, usingPostOffice: Bool, usingAlias: Bool, number: UInt32) -> UInt64 {
        let base = reg2 + (usingAlias ? 0 : 0x10000)
        let aperture: UInt64 = usingPostOffice ? 0 : 1
        return base + (aperture + 2 * UInt64(number)) * blockSize
    }
}

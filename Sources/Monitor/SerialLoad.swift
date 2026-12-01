// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Serial payload upload for the monitor's `load` command.
//
//   host:    load <addr> <size> [crc32]\r
//   monitor: ready\n
//   host:    raw bytes, 16 KB at a time; waits for a '.' after each chunk
//   monitor: '.' per chunk (or final partial chunk), then a result line:
//            loaded <size> bytes at <addr>, crc 0x........ OK | MISMATCH
//   2 s without a byte aborts with "load: timeout after <n> bytes".
//
// No escaping: the console is raw (QEMU stdio without mux, or hardware UART).

enum SerialLoad {
    static let chunk: UInt64 = 0x4000
    static let timeoutSeconds: UInt64 = 2

    static func receive(to addr: UInt64, size: UInt64, expectedCRC: UInt32?) {
        guard size > 0 else { Console.writeLine("load: size must be > 0"); return }
        let ramEnd = Platform.ramBase.raw + Platform.ramSize
        guard addr >= Platform.ramBase.raw, addr + size <= ramEnd, addr + size > addr else {
            Console.writeLine("load: range outside RAM"); return
        }
        if addr < Platform.imageEnd.raw && addr + size > Platform.imageStart.raw {
            Console.writeLine("load: range overlaps the running image"); return
        }
        PageAllocator.reserve(PhysicalAddress(addr), size: size)

        let dst = UnsafeMutablePointer<UInt8>(bitPattern: UInt(addr))!
        var crc = CRC32()
        var received: UInt64 = 0
        let ticksPerTimeout = SysReg.cntfrq * timeoutSeconds
        Console.writeLine("ready")
        while received < size {
            let deadline = SysReg.cntpct &+ ticksPerTimeout
            var byte: UInt8? = nil
            while byte == nil {
                Platform.petWatchdog()
                byte = Console.pollByte()
                if byte == nil && SysReg.cntpct > deadline {
                    Console.putByte(0x0a)
                    Console.write("load: timeout after "); Console.writeDecimal(received); Console.writeLine(" bytes")
                    return
                }
            }
            dst[Int(received)] = byte!
            crc.update(byte!)
            received += 1
            if received % chunk == 0 || received == size { Console.putByte(UInt8(ascii: ".")) }
        }
        Console.putByte(0x0a)
        Console.write("loaded "); Console.writeDecimal(received)
        Console.write(" bytes at "); Console.writeHex(addr)
        Console.write(", crc "); Console.writeHex(UInt64(crc.value), digits: 8)
        if let e = expectedCRC {
            if e == crc.value { Console.writeLine(" OK") }
            else { Console.write(" MISMATCH (expected "); Console.writeHex(UInt64(e), digits: 8); Console.writeLine(")") }
        } else {
            Console.putByte(0x0a)
        }
    }
}

// The other direction, for the monitor's `save` command.
//
//   host:    save <addr> <size>\r
//   monitor: sending <size> bytes<newline>
//   host:    reads exactly <size> raw bytes
//   monitor: <newline>sent <size> bytes, crc 0x........<newline>
//
// The console turns a newline into CRLF, so a host that waits for an exact
// "\n" after the count waits forever — wait for the end of the line. The
// payload itself goes out through `Console.writeRaw`, which does not
// translate: one byte in 256 of any binary is a newline.
//
// What it is for: a run on the machine leaves a console log, and a console
// log is a thing to read rather than a thing to check. With this, a run
// brings home the bytes — Apple's device tree, or the tree `boot` prepared —
// and the comparison happens on the host against a known-good copy.
enum SerialSave {
    static func send(from addr: UInt64, size: UInt64) {
        guard size > 0, size <= 64 * 1024 * 1024 else {
            Console.writeLine("save: size must be between 1 and 64 MiB"); return
        }
        guard addr + size > addr, let source = UnsafePointer<UInt8>(bitPattern: UInt(addr)) else {
            Console.writeLine("save: bad address"); return
        }
        Console.write("sending "); Console.writeDecimal(size); Console.writeLine(" bytes")
        Console.flush()

        var crc = CRC32()
        var sent: UInt64 = 0
        while sent < size {
            Platform.petWatchdog()
            let remaining = size - sent
            let run = remaining > 4096 ? 4096 : remaining
            let chunk = UnsafeBufferPointer(start: source + Int(sent), count: Int(run))
            Console.writeRaw(chunk)
            crc.update(chunk)
            sent += run
        }
        Console.flush()
        Console.putByte(0x0a)
        Console.write("sent "); Console.writeDecimal(sent)
        Console.write(" bytes, crc "); Console.writeHex(UInt64(crc.value), digits: 8)
        Console.putByte(0x0a)
    }
}

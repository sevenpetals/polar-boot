// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// A ring of recorded MMIO trace events (m1n1 streams these to the host; we keep
// the last N and dump them on demand). A real traced guest generates far too
// many accesses to print each one synchronously over the UART, so the fault
// path records into a preallocated ring and `trace dump` prints it afterward.
//
// The buffer is allocated once, from the monitor (`reset()`), before any traced
// guest runs — never from the exception handler, which only overwrites existing
// slots (no allocation, no ARC traffic: TraceRecord is trivial).

struct TraceRecord {
    var pc: UInt64 = 0
    var ipa: UInt64 = 0
    var pa: UInt64 = 0
    var value: UInt64 = 0
    var size: UInt32 = 0
    var write: Bool = false
}

enum MMIOTraceLog {
    static let capacity = 256

    nonisolated(unsafe) static var records = [TraceRecord](repeating: TraceRecord(), count: capacity)
    /// Index of the next slot to write.
    nonisolated(unsafe) static var head = 0
    /// Total events appended (may exceed capacity; the ring keeps the last N).
    nonisolated(unsafe) static var total = 0
    /// Set once the buffer is known-allocated, so the fault path never allocates.
    nonisolated(unsafe) static var ready = false

    /// Arm the ring: force the backing array to exist and start empty. Called
    /// from the monitor before a traced guest runs (heap is up there).
    static func reset() {
        _ = records[0]                 // force lazy global init off the fault path
        head = 0; total = 0; ready = true
    }

    /// Append one event. A no-op until `reset()` has run, so a stray fault before
    /// arming can never touch an uninitialised buffer.
    static func record(pc: UInt64, ipa: UInt64, pa: UInt64, size: UInt64, value: UInt64, write: Bool) {
        if !ready { return }
        records[head] = TraceRecord(pc: pc, ipa: ipa, pa: pa, value: value,
                                    size: UInt32(size), write: write)
        head = (head + 1) % capacity
        total += 1
    }

    /// Print the recorded events oldest-first. Reports how many were dropped when
    /// the ring wrapped.
    static func dump() {
        if total == 0 { Console.writeLine("trace: no events recorded"); return }
        let kept = total < capacity ? total : capacity
        let start = total < capacity ? 0 : head        // oldest slot
        if total > capacity {
            Console.write("trace: "); Console.writeDecimal(UInt64(total - capacity))
            Console.write(" events dropped (ring holds "); Console.writeDecimal(UInt64(capacity))
            Console.writeLine(")")
        }
        for k in 0..<kept {
            let r = records[(start + k) % capacity]
            Console.write(r.write ? "  W " : "  R ")
            Console.write("pc="); Console.writeHex(r.pc, digits: 10)
            Console.write(" ipa="); Console.writeHex(r.ipa, digits: 10)
            Console.write(" pa="); Console.writeHex(r.pa, digits: 10)
            Console.write(" sz="); Console.writeDecimal(UInt64(r.size))
            Console.write(" val="); Console.writeHex(r.value); Console.putByte(0x0a)
        }
        Console.write("trace: "); Console.writeDecimal(UInt64(kept))
        Console.writeLine(" events")
    }
}

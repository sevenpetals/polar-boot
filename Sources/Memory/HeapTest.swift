// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Bare-metal heap exercise for the monitor's `heap test`: random alloc/free
// with pattern checks, then a class-based linked list and a Swift Array to
// prove ARC and Array run on top of posix_memalign/free.

final class HeapTestNode {
    var value: UInt64
    var next: HeapTestNode?
    init(value: UInt64, next: HeapTestNode?) { self.value = value; self.next = next }
}

enum HeapTest {
    private static func fail(_ what: StaticString, _ detail: UInt64) -> Bool {
        Console.write("heap test FAILED: "); Console.write(what); Console.write(" "); Console.writeHex(detail); Console.putByte(0x0a)
        return false
    }

    /// Returns true on success; prints "heap test OK".
    @discardableResult
    static func run(rounds: Int = 200) -> Bool {
        let baselineUsed = Heap.usedBlocks
        let baselineLarge = Heap.largeAllocations

        // 1. random sizes across all classes and into large territory
        let slots = 64
        let ptrs = UnsafeMutablePointer<UInt64>.allocate(capacity: slots)
        let sizes = UnsafeMutablePointer<UInt64>.allocate(capacity: slots)
        for i in 0..<slots { ptrs[i] = 0; sizes[i] = 0 }
        var lcg: UInt64 = 0x9e37_79b9_7f4a_7c15
        func next() -> UInt64 { lcg = lcg &* 6364136223846793005 &+ 1442695040888963407; return lcg >> 33 }
        var ok = true
        for _ in 0..<rounds {
            Platform.petWatchdog()
            let s = Int(next() % UInt64(slots))
            if ptrs[s] != 0 {
                let p = UnsafeMutablePointer<UInt8>(bitPattern: UInt(ptrs[s]))!
                let pat = UInt8(truncatingIfNeeded: sizes[s] ^ UInt64(s))
                for i in 0..<Int(sizes[s]) where p[i] != pat { ok = fail("pattern at", ptrs[s] + UInt64(i)); break }
                Heap.free(ptrs[s]); ptrs[s] = 0
                if !ok { break }
            } else {
                let size = 1 + next() % 20000
                let p = Heap.allocate(size: size, alignment: 16)
                if p == 0 { ok = fail("allocate size", size); break }
                if p & 0xf != 0 { ok = fail("misaligned", p); break }
                let bytes = UnsafeMutablePointer<UInt8>(bitPattern: UInt(p))!
                let pat = UInt8(truncatingIfNeeded: size ^ UInt64(s))
                for i in 0..<Int(size) { bytes[i] = pat }
                ptrs[s] = p; sizes[s] = size
            }
        }
        for i in 0..<slots where ptrs[i] != 0 { Heap.free(ptrs[i]) }
        ptrs.deallocate(); sizes.deallocate()
        if !ok { return false }

        // 2. over-aligned request
        let big = Heap.allocate(size: 100, alignment: 4096)
        if big == 0 || big & 0xfff != 0 { return fail("aligned alloc", big) }
        Heap.free(big)

        // 3. classes + ARC
        var head: HeapTestNode? = nil
        for i in 0..<100 { head = HeapTestNode(value: UInt64(i), next: head) }
        var sum: UInt64 = 0
        var n = head
        while let node = n { sum += node.value; n = node.next }
        if sum != 4950 { return fail("linked list sum", sum) }
        head = nil; n = nil                          // releases the whole chain

        // 4. Array growth
        var arr: [UInt64] = []
        for i in 0..<1000 { arr.append(UInt64(i)) }
        var asum: UInt64 = 0
        for v in arr { asum += v }
        if asum != 499_500 || arr.count != 1000 { return fail("array sum", asum) }
        arr = []

        if Heap.usedBlocks != baselineUsed { return fail("leaked blocks", Heap.usedBlocks - baselineUsed) }
        if Heap.largeAllocations != baselineLarge { return fail("leaked large", Heap.largeAllocations) }
        Console.writeLine("heap test OK")
        return true
    }
}

import Foundation
import Synchronization

/// Lock-free single-producer / single-consumer float ring buffer.
final class RingBuffer: @unchecked Sendable {
    let capacity: Int
    private let mask: Int
    private let data: UnsafeMutablePointer<Float>
    private let writePos = Atomic<Int>(0)
    private let readPos = Atomic<Int>(0)

    init(capacityPowerOfTwo: Int) {
        precondition(capacityPowerOfTwo & (capacityPowerOfTwo - 1) == 0)
        capacity = capacityPowerOfTwo
        mask = capacityPowerOfTwo - 1
        data = .allocate(capacity: capacityPowerOfTwo)
        data.initialize(repeating: 0, count: capacityPowerOfTwo)
    }

    deinit { data.deallocate() }

    var available: Int { writePos.load(ordering: .acquiring) - readPos.load(ordering: .acquiring) }

    /// Producer. Drops the oldest data if the consumer falls far behind.
    func write(_ src: UnsafePointer<Float>, count: Int) {
        let w = writePos.load(ordering: .relaxed)
        for i in 0..<count { data[(w + i) & mask] = src[i] }
        writePos.store(w + count, ordering: .releasing)
    }

    /// Consumer: pops one sample. Caller must check `available` first.
    @inline(__always) func pop() -> Float {
        let r = readPos.load(ordering: .relaxed)
        let v = data[r & mask]
        readPos.store(r + 1, ordering: .releasing)
        return v
    }

    /// Consumer: discards samples so that at most `keep` remain.
    func trim(keep: Int) {
        let w = writePos.load(ordering: .acquiring)
        let r = readPos.load(ordering: .relaxed)
        if w - r > keep { readPos.store(w - keep, ordering: .releasing) }
    }
}

/// A Float stored in an atomic, for meters and stats crossing threads.
final class AtomicFloat: @unchecked Sendable {
    private let bits = Atomic<UInt32>(0)
    var value: Float {
        get { Float(bitPattern: bits.load(ordering: .relaxed)) }
        set { bits.store(newValue.bitPattern, ordering: .relaxed) }
    }
}

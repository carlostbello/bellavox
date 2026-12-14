import Synchronization

/// Fixed-capacity, lock-free, single-producer / single-consumer ring of trivially copyable
/// elements.
///
/// Real-time rules (producer side): no allocation, no locks, no Objective-C messaging. Storage is
/// allocated once in `init`. Indices are monotonically increasing element counts (an `Int`
/// cannot overflow in practice: 2^63 samples is ~600,000 years at 48 kHz). The producer
/// publishes with `.releasing`; the consumer observes with `.acquiring`, and vice versa for the
/// read index, so element bytes are always visible before their index.
///
/// Overflow policy: a write that does not fit is dropped whole (newest data is lost) and
/// counted. The producer never blocks and never overwrites unread data.
public final class SPSCRingBuffer<Element: BitwiseCopyable>: @unchecked Sendable {
    public let capacity: Int
    private let storage: UnsafeMutablePointer<Element>
    private let zero: Element
    private let writeCount = Atomic<Int>(0)
    private let readCount = Atomic<Int>(0)
    private let droppedCount = Atomic<Int>(0)

    /// - Parameters:
    ///   - capacity: number of elements; must be > 0.
    ///   - zero: value used to initialize storage and to scrub slots after they are read.
    public init(capacity: Int, zero: Element) {
        precondition(capacity > 0, "SPSCRingBuffer capacity must be positive")
        self.capacity = capacity
        self.zero = zero
        storage = UnsafeMutablePointer<Element>.allocate(capacity: capacity)
        storage.initialize(repeating: zero, count: capacity)
    }

    deinit {
        // Element is BitwiseCopyable (trivial): no deinitialization required.
        storage.deallocate()
    }

    // MARK: Producer (one thread only)

    /// Free space as seen by the producer.
    public var writableCount: Int {
        let w = writeCount.load(ordering: .relaxed)
        let r = readCount.load(ordering: .acquiring)
        return capacity - (w - r)
    }

    /// Copies `count` elements to `offset` elements past the current (unpublished) write
    /// position. Does not publish. The caller must have checked `writableCount >= offset + count`.
    @inline(__always)
    public func stage(_ source: UnsafePointer<Element>, count: Int, offset: Int = 0) {
        guard count > 0 else { return }
        let w = writeCount.load(ordering: .relaxed)
        var index = (w + offset) % capacity
        var remaining = count
        var src = source
        while remaining > 0 {
            let n = min(remaining, capacity - index)
            (storage + index).update(from: src, count: n)
            src += n
            remaining -= n
            index = 0
        }
    }

    /// Makes `count` staged elements visible to the consumer.
    @inline(__always)
    public func publish(_ count: Int) {
        guard count > 0 else { return }
        let w = writeCount.load(ordering: .relaxed)
        writeCount.store(w + count, ordering: .releasing)
    }

    /// Convenience: writes the whole buffer or drops it (and counts the drop).
    @discardableResult
    public func write(_ source: UnsafeBufferPointer<Element>) -> Bool {
        guard let base = source.baseAddress, source.count > 0 else { return true }
        guard writableCount >= source.count else {
            noteDropped(source.count)
            return false
        }
        stage(base, count: source.count)
        publish(source.count)
        return true
    }

    /// Records elements the producer had to discard.
    @inline(__always)
    public func noteDropped(_ count: Int) {
        _ = droppedCount.add(count, ordering: .relaxed)
    }

    // MARK: Consumer (one thread only)

    /// Elements available to the consumer.
    public var readableCount: Int {
        let w = writeCount.load(ordering: .acquiring)
        let r = readCount.load(ordering: .relaxed)
        return w - r
    }

    /// Copies up to `count` elements into `destination`, scrubs the read slots with `zero`
    /// (so audio does not linger in the ring), then releases them to the producer.
    /// Returns the number of elements copied.
    @discardableResult
    public func read(into destination: UnsafeMutablePointer<Element>, count: Int) -> Int {
        let n = min(count, readableCount)
        guard n > 0 else { return 0 }
        let r = readCount.load(ordering: .relaxed)
        var index = r % capacity
        var remaining = n
        var dst = destination
        while remaining > 0 {
            let chunk = min(remaining, capacity - index)
            dst.update(from: storage + index, count: chunk)
            (storage + index).update(repeating: zero, count: chunk)
            dst += chunk
            remaining -= chunk
            index = 0
        }
        readCount.store(r + n, ordering: .releasing)
        return n
    }

    /// Reads up to `count` elements into a new array (consumer side; allocates).
    public func read(count: Int) -> [Element] {
        let n = min(count, readableCount)
        guard n > 0 else { return [] }
        return [Element](unsafeUninitializedCapacity: n) { buffer, initialized in
            guard let base = buffer.baseAddress else {
                initialized = 0
                return
            }
            initialized = read(into: base, count: n)
        }
    }

    /// Total elements dropped by the producer since creation.
    public var droppedTotal: Int { droppedCount.load(ordering: .relaxed) }
}

/// The capture sample ring: `Float` samples.
public typealias SPSCRing = SPSCRingBuffer<Float>

/// Per-block host-time record written by the real-time producer alongside its samples.
public struct BlockStamp: Sendable, Equatable, BitwiseCopyable {
    /// Bit set in `flags` when the block's samples are interleaved (frame-major).
    /// When clear, samples are channel-major: all of channel 0, then channel 1, ...
    public static let interleavedFlag: UInt16 = 1

    /// Raw `mach_absolute_time` ticks of the block's first frame; 0 when the host time was invalid.
    public var hostTicks: UInt64
    public var sampleRate: Double
    public var frameCount: UInt32
    public var channelCount: UInt16
    public var flags: UInt16
    var droppedBefore = 0

    public init(hostTicks: UInt64, sampleRate: Double, frameCount: UInt32, channelCount: UInt16, flags: UInt16 = 0) {
        self.hostTicks = hostTicks
        self.sampleRate = sampleRate
        self.frameCount = frameCount
        self.channelCount = channelCount
        self.flags = flags
    }

    public static let empty = BlockStamp(hostTicks: 0, sampleRate: 0, frameCount: 0, channelCount: 0)

    public var isInterleaved: Bool { flags & BlockStamp.interleavedFlag != 0 }
    public var sampleCount: Int { Int(frameCount) * Int(channelCount) }
}

/// A sample ring plus a companion block-stamp ring. One real-time producer writes a block's
/// samples, then its stamp; one consumer pops (stamp, samples) pairs. A block is accepted or
/// dropped atomically.
public final class StampedSampleRing: Sendable {
    public let samples: SPSCRing
    public let stamps: SPSCRingBuffer<BlockStamp>
    private let droppedBlocks = Atomic<Int>(0)

    public init(sampleCapacity: Int, blockCapacity: Int = 1024) {
        samples = SPSCRing(capacity: max(1, sampleCapacity), zero: 0)
        stamps = SPSCRingBuffer<BlockStamp>(capacity: max(1, blockCapacity), zero: .empty)
    }

    static func supports(rate: Double, channels: Int) -> Bool {
        (1_000...768_000).contains(rate) && (1...Int(UInt16.max)).contains(channels)
    }

    /// Capacity sized for `seconds` of audio, rounded up to a power of two and capped at 32 MiB.
    public static func sized(sampleRate: Double, channels: Int, seconds: Double) -> StampedSampleRing {
        let requested = sampleRate * Double(max(1, channels)) * seconds
        let wanted = Int(min(8_388_608, max(16_384, requested.isFinite ? requested.rounded(.up) : 0)))
        var capacity = 1
        while capacity < wanted { capacity <<= 1 }
        return StampedSampleRing(sampleCapacity: capacity)
    }

    // MARK: Producer

    @inline(__always)
    public func canAccept(sampleCount: Int) -> Bool {
        samples.writableCount >= sampleCount && stamps.writableCount >= 1
    }

    @inline(__always)
    public func dropBlock(sampleCount: Int) {
        _ = droppedBlocks.add(1, ordering: .relaxed)
        samples.noteDropped(sampleCount)
    }

    /// Publishes `sampleCount` staged samples, then the stamp that describes them.
    @inline(__always)
    public func commit(sampleCount: Int, stamp: BlockStamp) {
        var stamp = stamp
        stamp.droppedBefore = droppedBlockCount
        samples.publish(sampleCount)
        withUnsafePointer(to: stamp) { stamps.stage($0, count: 1) }
        stamps.publish(1)
    }

    // MARK: Consumer

    /// Pops the oldest complete block, or nil when empty.
    public func popBlock() -> (stamp: BlockStamp, samples: [Float])? {
        guard stamps.readableCount >= 1 else { return nil }
        var stamp = BlockStamp.empty
        _ = withUnsafeMutablePointer(to: &stamp) { stamps.read(into: $0, count: 1) }
        // Samples were published before the stamp, so they are visible now.
        let block = samples.read(count: stamp.sampleCount)
        return (stamp, block)
    }

    /// Number of whole blocks the producer dropped because the ring was full.
    public var droppedBlockCount: Int { droppedBlocks.load(ordering: .relaxed) }
}

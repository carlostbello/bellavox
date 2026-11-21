import LVCore
import Synchronization

/// Host-time <-> sample-index mapping used by every slicing and excision path, so rounding is
/// identical everywhere.
///
/// Sample `i` of a stream whose first sample is at `origin` has timestamp
/// `origin + floor(i * 1e9 / sampleRate)` ns. A host time `t` maps to the first sample whose
/// timestamp is `>= t` (ceiling). Therefore a half-open interval `[a, b)` covers exactly the
/// samples with timestamps in `[a, b)`, and `index(of: time(ofIndex: i)) == i`.
public enum SampleClock {
    private static let nanosPerSecond: UInt64 = 1_000_000_000

    /// First sample index whose timestamp is `>= t`. Returns 0 when `t <= origin`.
    public static func index(of t: HostTime, origin: HostTime, sampleRate: Int = CanonicalAudio.sampleRateInt) -> Int {
        guard t > origin, sampleRate > 0 else { return 0 }
        let delta = t.nanos - origin.nanos
        let product = delta.multipliedFullWidth(by: UInt64(sampleRate))
        let (quotient, remainder) = nanosPerSecond.dividingFullWidth(product)
        let base = Int(clamping: quotient)
        return remainder > 0 ? base &+ 1 : base
    }

    /// Timestamp of sample `i`.
    public static func time(ofIndex i: Int, origin: HostTime, sampleRate: Int = CanonicalAudio.sampleRateInt) -> HostTime {
        guard i > 0, sampleRate > 0 else { return origin }
        let product = UInt64(i).multipliedFullWidth(by: nanosPerSecond)
        let (quotient, _) = UInt64(sampleRate).dividingFullWidth(product)
        return HostTime(nanos: origin.nanos &+ quotient)
    }

    /// Clamped index of `t` within a block of `count` samples starting at `origin`.
    public static func clampedIndex(of t: HostTime, origin: HostTime, count: Int, sampleRate: Int = CanonicalAudio.sampleRateInt) -> Int {
        min(max(0, index(of: t, origin: origin, sampleRate: sampleRate)), count)
    }
}

/// Lock-free post-excision level for the HUD meter: a Float32 stored as its bit pattern.
public final class LevelMeter: Sendable {
    private let bits = Atomic<UInt32>(0)

    public init() {}

    public func set(_ value: Float) {
        let clamped: Float = value.isFinite ? min(max(value, 0), 1) : 0
        bits.store(clamped.bitPattern, ordering: .relaxed)
    }

    public var value: Float { Float(bitPattern: bits.load(ordering: .relaxed)) }

    /// Root-mean-square of `samples` (0 for an empty input).
    public static func rms<C: Collection>(_ samples: C) -> Float where C.Element == Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Double = 0
        for s in samples where s.isFinite { sum += Double(s) * Double(s) }
        return Float((sum / Double(samples.count)).squareRoot())
    }
}

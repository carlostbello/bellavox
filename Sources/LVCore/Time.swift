import Darwin
import Foundation

/// Identity of one dictation, meeting-finalize or tool job. Preserved across every async handoff.
public struct JobID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let raw: UUID
    public init(_ raw: UUID = UUID()) { self.raw = raw }
    /// Short, non-sensitive prefix suitable for logs.
    public var description: String { String(raw.uuidString.prefix(8)) }
}

/// A point on the monotonic host clock (`mach_absolute_time` domain), in nanoseconds.
/// Never derived from wall-clock time. Used for capture alignment, mute ranges and gaps.
public struct HostTime: Comparable, Hashable, Sendable, Codable {
    public let nanos: UInt64

    public init(nanos: UInt64) { self.nanos = nanos }

    /// Converts raw `mach_absolute_time` ticks (e.g. `AVAudioTime.hostTime`) to nanoseconds
    /// without intermediate overflow.
    public init(machTicks: UInt64) {
        let tb = HostTime.timebase
        if tb.numer == tb.denom {
            self.nanos = machTicks
        } else {
            let (hi, lo) = machTicks.multipliedFullWidth(by: UInt64(tb.numer))
            self.nanos = UInt64(tb.denom).dividingFullWidth((hi, lo)).quotient
        }
    }

    /// The equivalent raw `mach_absolute_time` tick count.
    public var machTicks: UInt64 {
        let tb = HostTime.timebase
        if tb.numer == tb.denom { return nanos }
        let (hi, lo) = nanos.multipliedFullWidth(by: UInt64(tb.denom))
        return UInt64(tb.numer).dividingFullWidth((hi, lo)).quotient
    }

    public static func now() -> HostTime { HostTime(machTicks: mach_absolute_time()) }

    public static func < (a: HostTime, b: HostTime) -> Bool { a.nanos < b.nanos }

    /// Signed seconds from `other` to `self`.
    public func seconds(since other: HostTime) -> Double {
        if nanos >= other.nanos { return Double(nanos - other.nanos) / 1e9 }
        return -Double(other.nanos - nanos) / 1e9
    }

    public func adding(seconds: Double) -> HostTime {
        if seconds >= 0 { return HostTime(nanos: nanos &+ UInt64((seconds * 1e9).rounded())) }
        let d = UInt64((-seconds * 1e9).rounded())
        return HostTime(nanos: nanos > d ? nanos - d : 0)
    }

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()
}

/// Injectable monotonic clock so state machines can be tested deterministically.
public protocol HostClock: Sendable {
    func now() -> HostTime
}

public struct SystemHostClock: HostClock {
    public init() {}
    public func now() -> HostTime { HostTime.now() }
}

import LVCore

/// A mute interval that may still be open (`end == nil` means "muted until further notice").
public struct MuteInterval: Sendable, Hashable {
    public let start: HostTime
    public let end: HostTime?

    public init(start: HostTime, end: HostTime?) {
        self.start = start
        if let end { self.end = max(start, end) } else { self.end = nil }
    }

    public init(_ range: MuteRange) {
        self.init(start: range.start, end: range.end)
    }

    public var isOpen: Bool { end == nil }

    /// Closes an open interval at `time` (never before `start`). Closed intervals are unchanged.
    public func closed(at time: HostTime) -> MuteInterval {
        end == nil ? MuteInterval(start: start, end: max(start, time)) : self
    }
}

/// Removes muted samples from a canonical stream. Pure and total.
///
/// THE privacy invariant of dictation: every sample whose timestamp falls in a mute interval is
/// absent from the output. Excision (not zero-fill) is used so nothing muted can be reconstructed
/// (docs/implementation-plan.md §1.8). Ranges are half-open `[start, end)` in host time; an open
/// interval extends past the end of the block.
public enum MuteExcisor {
    public struct Result: Sendable, Equatable {
        /// Samples with every muted index removed.
        public let samples: [Float]
        /// What was removed, clamped to the input block and merged, in host time.
        public let excised: [MuteRange]
        public let removedSampleCount: Int
    }

    /// Sorted, merged, non-empty index ranges of `[0, count)` that are muted.
    public static func mutedIndexRanges(count: Int, start: HostTime, sampleRate: Int = CanonicalAudio.sampleRateInt, intervals: [MuteInterval]) -> [Range<Int>] {
        guard count > 0, !intervals.isEmpty else { return [] }
        var ranges: [Range<Int>] = []
        ranges.reserveCapacity(intervals.count)
        for interval in intervals {
            let lower = SampleClock.clampedIndex(of: interval.start, origin: start, count: count, sampleRate: sampleRate)
            let upper: Int
            if let end = interval.end {
                upper = SampleClock.clampedIndex(of: end, origin: start, count: count, sampleRate: sampleRate)
            } else {
                upper = count
            }
            if upper > lower { ranges.append(lower..<upper) }
        }
        guard ranges.count > 1 else { return ranges }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Int>] = [ranges[0]]
        for r in ranges.dropFirst() {
            let last = merged[merged.count - 1]
            if r.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }
        return merged
    }

    public static func excise(_ samples: [Float], start: HostTime, sampleRate: Int = CanonicalAudio.sampleRateInt, intervals: [MuteInterval]) -> Result {
        let muted = mutedIndexRanges(count: samples.count, start: start, sampleRate: sampleRate, intervals: intervals)
        guard !muted.isEmpty else {
            return Result(samples: samples, excised: [], removedSampleCount: 0)
        }
        var kept: [Float] = []
        let removed = muted.reduce(0) { $0 + $1.count }
        kept.reserveCapacity(samples.count - removed)
        var cursor = 0
        for r in muted {
            if r.lowerBound > cursor { kept.append(contentsOf: samples[cursor..<r.lowerBound]) }
            cursor = r.upperBound
        }
        if cursor < samples.count { kept.append(contentsOf: samples[cursor..<samples.count]) }
        let excised = muted.map {
            MuteRange(
                start: SampleClock.time(ofIndex: $0.lowerBound, origin: start, sampleRate: sampleRate),
                end: SampleClock.time(ofIndex: $0.upperBound, origin: start, sampleRate: sampleRate)
            )
        }
        return Result(samples: kept, excised: excised, removedSampleCount: removed)
    }

    /// Convenience for closed ranges.
    public static func excise(_ samples: [Float], start: HostTime, sampleRate: Int = CanonicalAudio.sampleRateInt, ranges: [MuteRange]) -> Result {
        excise(samples, start: start, sampleRate: sampleRate, intervals: ranges.map { MuteInterval($0) })
    }

    /// Merges host-time ranges that overlap or touch.
    public static func merge(_ ranges: [MuteRange]) -> [MuteRange] {
        let sorted = ranges.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        var out: [MuteRange] = []
        for r in sorted {
            if let last = out.last, r.start <= last.end {
                out[out.count - 1] = MuteRange(start: last.start, end: max(last.end, r.end))
            } else {
                out.append(r)
            }
        }
        return out
    }
}

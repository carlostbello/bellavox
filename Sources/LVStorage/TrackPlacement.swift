import Foundation
import LVCore

/// Pure placement math for meeting tracks: where a captured chunk lands on the track, given
/// how many samples have been written so far. Track sample `i` is meeting time `i / 16 kHz`
/// after `origin`, so track time always equals meeting time.
///
/// - A chunk that starts after the cursor (beyond `toleranceSamples`) is preceded by zeros.
/// - A chunk that starts before the cursor (overlap) has its leading samples dropped.
/// - A chunk within `toleranceSamples` of the cursor is written contiguously (absorbs host-time
///   jitter without inserting 1-sample gaps or drops; each chunk re-anchors, so jitter never
///   accumulates beyond the tolerance).
/// - Samples before `origin` (negative indices) are dropped.
public enum TrackPlacement {
    /// Default jitter tolerance: 2 ms at 16 kHz.
    public static let defaultToleranceSamples: Int64 = 32

    public struct Plan: Sendable, Equatable {
        /// Zero samples to write before the chunk's data.
        public let zeroFill: Int64
        /// Leading chunk samples to drop.
        public let skip: Int
        /// Chunk samples to write after `skip`.
        public let count: Int
        public init(zeroFill: Int64, skip: Int, count: Int) {
            self.zeroFill = zeroFill
            self.skip = skip
            self.count = count
        }
        /// Cursor after applying this plan.
        public func cursor(after cursor: Int64) -> Int64 { cursor + zeroFill + Int64(count) }
    }

    /// Nearest sample index of `time` relative to `origin` (may be negative).
    public static func sampleIndex(of time: HostTime, origin: HostTime, sampleRate: Double = CanonicalAudio.sampleRate) -> Int64 {
        Int64((time.seconds(since: origin) * sampleRate).rounded())
    }

    public static func plan(cursor: Int64, chunkStart: Int64, chunkCount: Int, toleranceSamples: Int64 = defaultToleranceSamples) -> Plan {
        guard chunkCount > 0 else { return Plan(zeroFill: 0, skip: 0, count: 0) }
        // Drop samples before the origin first.
        var start = chunkStart
        var skip = 0
        if start < 0 {
            let drop = Int(min(Int64(chunkCount), -start))
            skip = drop
            start = 0
        }
        let remaining = chunkCount - skip
        guard remaining > 0 else { return Plan(zeroFill: 0, skip: chunkCount, count: 0) }

        let delta = start - cursor
        if abs(delta) <= toleranceSamples {
            return Plan(zeroFill: 0, skip: skip, count: remaining)
        }
        if delta > 0 {
            return Plan(zeroFill: delta, skip: skip, count: remaining)
        }
        // Overlap: drop what is already on the track.
        let overlap = Int(min(Int64(remaining), -delta))
        return Plan(zeroFill: 0, skip: skip + overlap, count: remaining - overlap)
    }
}

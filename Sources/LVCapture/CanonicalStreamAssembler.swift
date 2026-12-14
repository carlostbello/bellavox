import LVCore

/// Output of the off-real-time consumer: canonical samples placed on the host-time timeline,
/// or a discontinuity.
public enum CanonicalStreamEvent: Sendable, Equatable {
    /// 16 kHz mono samples; the first sample's host time is `start`. `startsSegment` is true for
    /// the first samples after a discontinuity (or the very first samples).
    case samples([Float], start: HostTime, startsSegment: Bool)
    case gap(TimelineGap)
}

/// Turns stamped device-format blocks into canonical events. Not thread-safe; confine to one
/// consumer queue. Shared by dictation and meeting capture.
///
/// Timing model: within a segment, canonical sample `k` is at `segmentOrigin + k / 16 kHz`,
/// where `segmentOrigin` is the host time of the segment's first device frame. A new segment
/// starts when a block's host time deviates from the expected continuation by more than
/// `discontinuityTolerance`, when the device sample rate changes, or after a producer drop.
/// Timestamps are never stretched across a gap.
public final class CanonicalStreamAssembler {
    public var discontinuityTolerance: Double = 0.020
    public let downmix: DownmixMode

    private var resampler: CanonicalResampler?
    private var rate: Double = 0
    private var origin = HostTime(nanos: 0)
    private var emitted = 0
    private var expectedNext: HostTime?
    private var pendingSegmentStart = false
    private var lastDroppedBlocks = 0
    private weak var lastRing: StampedSampleRing?
    private var ringChanged = false

    public init(downmix: DownmixMode = .average) {
        self.downmix = downmix
    }

    /// Host time just past the last canonical sample emitted (nil before any output).
    public var timelineEnd: HostTime? {
        guard resampler != nil else { return nil }
        return SampleClock.time(ofIndex: emitted, origin: origin)
    }

    /// Host time just past the last device frame ingested.
    public var ingestedEnd: HostTime? { expectedNext }

    /// Drains every complete block currently in `ring`.
    public func drain(_ ring: StampedSampleRing, now: HostTime) throws -> [CanonicalStreamEvent] {
        if lastRing !== ring {
            // A new producer ring (engine restart) starts its drop counter at zero.
            lastRing = ring
            ringChanged = expectedNext != nil
            lastDroppedBlocks = 0
        }
        var events: [CanonicalStreamEvent] = []
        while let block = ring.popBlock() {
            events += try ingest(block.stamp, samples: block.samples, droppedBlocks: block.stamp.droppedBefore, fallbackNow: now)
        }
        return events
    }

    /// Ingests one device-format block. `droppedBlocks` is the producer's cumulative drop count.
    public func ingest(_ stamp: BlockStamp, samples: [Float], droppedBlocks: Int = 0, fallbackNow: HostTime) throws -> [CanonicalStreamEvent] {
        let frames = Int(stamp.frameCount)
        let channels = Int(stamp.channelCount)
        guard frames > 0, StampedSampleRing.supports(rate: stamp.sampleRate, channels: channels),
              samples.count == frames * channels else { return [] }

        let host: HostTime = stamp.hostTicks != 0 ? HostTime(machTicks: stamp.hostTicks) : (expectedNext ?? fallbackNow)
        let dropped = droppedBlocks > lastDroppedBlocks
        lastDroppedBlocks = max(lastDroppedBlocks, droppedBlocks)
        let rateChanged = resampler != nil && stamp.sampleRate != rate
        var discontinuous = dropped || ringChanged
        ringChanged = false
        if let expected = expectedNext, abs(host.seconds(since: expected)) > discontinuityTolerance {
            discontinuous = true
        }

        var events: [CanonicalStreamEvent] = []
        if let current = resampler, rateChanged || discontinuous {
            // Close the current segment: its trailing frames belong to the old origin.
            events += emit(try current.flush())
            if let expected = expectedNext, host > expected {
                let reason: GapReason = dropped ? .overflow : (rateChanged ? .deviceChanged : .interrupted)
                events.append(.gap(TimelineGap(start: expected, end: host, reason: reason)))
            }
        }
        if resampler == nil || rateChanged {
            resampler = try CanonicalResampler(inputSampleRate: stamp.sampleRate)
            rate = stamp.sampleRate
        }
        if expectedNext == nil || rateChanged || discontinuous {
            origin = host
            emitted = 0
            pendingSegmentStart = true
        }

        let mono = CanonicalResampler.downmix(samples, channels: channels, frames: frames, interleaved: stamp.isInterleaved, mode: downmix)
        if let resampler {
            events += emit(try resampler.process(mono))
        }
        expectedNext = host.adding(seconds: Double(frames) / stamp.sampleRate)
        return events
    }

    /// Flushes the converter tail at end of capture.
    public func flush() throws -> [CanonicalStreamEvent] {
        guard let resampler else { return [] }
        return emit(try resampler.flush())
    }

    /// Forgets all timing state (next block starts a fresh segment).
    public func reset() {
        resampler?.reset()
        resampler = nil
        rate = 0
        origin = HostTime(nanos: 0)
        emitted = 0
        expectedNext = nil
        pendingSegmentStart = false
        lastDroppedBlocks = 0
        lastRing = nil
        ringChanged = false
    }

    private func emit(_ samples: [Float]) -> [CanonicalStreamEvent] {
        guard !samples.isEmpty else { return [] }
        let start = SampleClock.time(ofIndex: emitted, origin: origin)
        emitted += samples.count
        let starts = pendingSegmentStart
        pendingSegmentStart = false
        return [.samples(samples, start: start, startsSegment: starts)]
    }
}

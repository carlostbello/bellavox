import LVCore

/// Pure dictation buffer over the canonical (16 kHz) host-time timeline: rolling pre-roll,
/// job window, mute intervals, max-length clipping, gaps, and post-excision slicing.
///
/// `MicrophoneRecorder` feeds it from its consumer queue; tests drive it directly.
///
/// Privacy: `finish` returns only post-excision audio and then discards every sample up to the
/// end of the job, so muted audio can never resurface as the next job's pre-roll. `cancel`
/// discards everything.
public struct DictationTimeline: Sendable {
    public struct Segment: Sendable, Equatable {
        public var start: HostTime
        public var samples: [Float]
        public init(start: HostTime, samples: [Float]) {
            self.start = start
            self.samples = samples
        }
        public var end: HostTime { SampleClock.time(ofIndex: samples.count, origin: start, sampleRate: CanonicalAudio.sampleRateInt) }
    }

    public let preRollSeconds: Double
    public let maxDictationSeconds: Double
    /// Contiguity tolerance when appending without an explicit segment break (~2 samples).
    public var contiguityToleranceSeconds: Double = 0.000_125

    public private(set) var segments: [Segment] = []
    public private(set) var gaps: [TimelineGap] = []
    public private(set) var activeJob: JobID?
    public private(set) var pressedAt: HostTime?
    public private(set) var mutes: [MuteInterval] = []
    /// True once audio beyond `pressedAt + maxDictationSeconds` was dropped for the active job.
    public private(set) var reachedMaximum = false

    public init(preRollSeconds: Double, maxDictationSeconds: Double) {
        self.preRollSeconds = max(0, preRollSeconds)
        self.maxDictationSeconds = max(0, maxDictationSeconds)
    }

    public init(config: CaptureConfig) {
        self.init(preRollSeconds: config.preRollSeconds, maxDictationSeconds: config.maxDictationSeconds)
    }

    /// Host time just past the newest buffered sample.
    public var latestTime: HostTime? { segments.last?.end }

    public var bufferedSampleCount: Int { segments.reduce(0) { $0 + $1.samples.count } }

    public var isMuted: Bool { mutes.last?.isOpen ?? false }

    // MARK: Feeding

    /// Appends canonical samples whose first sample is at `start`. Returns the RMS of the part
    /// that is not muted (0 when all of it is muted), for the HUD meter.
    @discardableResult
    public mutating func append(_ samples: [Float], start: HostTime, startsSegment: Bool) -> Float {
        guard !samples.isEmpty else { return 0 }
        var chunk = samples
        if let pressedAt, activeJob != nil {
            let limit = pressedAt.adding(seconds: maxDictationSeconds)
            let keep = SampleClock.clampedIndex(of: limit, origin: start, count: chunk.count)
            if keep < chunk.count {
                reachedMaximum = true
                chunk.removeSubrange(keep..<chunk.count)
            }
            if chunk.isEmpty { return 0 }
        }

        let level: Float
        if activeJob != nil, !mutes.isEmpty {
            level = LevelMeter.rms(MuteExcisor.excise(chunk, start: start, intervals: mutes).samples)
        } else {
            level = LevelMeter.rms(chunk)
        }

        if !startsSegment, let last = segments.last,
           abs(start.seconds(since: last.end)) <= contiguityToleranceSeconds {
            segments[segments.count - 1].samples.append(contentsOf: chunk)
        } else {
            segments.append(Segment(start: start, samples: chunk))
        }
        trim()
        return level
    }

    public mutating func recordGap(_ gap: TimelineGap) {
        gaps.append(gap)
    }

    // MARK: Job lifecycle

    /// Starts a job. Any previous job is discarded (its audio stays only as rolling pre-roll
    /// and is still subject to normal trimming).
    public mutating func begin(_ job: JobID, pressedAt: HostTime) {
        // Replacing a job that has mute intervals: its buffered audio may contain muted samples
        // that would otherwise survive as the new job's pre-roll. Drop it all (Neon review #14).
        if activeJob != nil, !mutes.isEmpty {
            segments = []
        }
        activeJob = job
        self.pressedAt = pressedAt
        mutes = []
        reachedMaximum = false
        trim()
    }

    /// Opens or closes a mute interval at the event time. Returns false when ignored
    /// (wrong job, or no state change).
    @discardableResult
    public mutating func setMuted(_ muted: Bool, at time: HostTime, job: JobID) -> Bool {
        guard activeJob == job else { return false }
        if muted {
            if isMuted { return false }
            mutes.append(MuteInterval(start: time, end: nil))
        } else {
            guard let last = mutes.last, last.isOpen else { return false }
            mutes[mutes.count - 1] = last.closed(at: time)
        }
        return true
    }

    /// Returns post-excision audio for `[pressedAt - preRoll, min(end, pressedAt + max))` and ends
    /// the job. Throws `jobMismatch` if `job` is not active.
    public mutating func finish(_ job: JobID, end: HostTime) throws -> AudioSpan {
        guard let active = activeJob, active == job, let pressedAt else { throw CaptureError.jobMismatch }
        let from = pressedAt.adding(seconds: -preRollSeconds)
        let limit = pressedAt.adding(seconds: maxDictationSeconds)
        let to = max(from, min(end, limit))
        let intervals = mutes.map { $0.closed(at: to) }

        var out: [Float] = []
        var excised: [MuteRange] = []
        var spanStart: HostTime?
        for segment in segments {
            let lo = SampleClock.clampedIndex(of: from, origin: segment.start, count: segment.samples.count)
            let hi = SampleClock.clampedIndex(of: to, origin: segment.start, count: segment.samples.count)
            guard hi > lo else { continue }
            let sliceStart = SampleClock.time(ofIndex: lo, origin: segment.start)
            if spanStart == nil { spanStart = sliceStart }
            let result = MuteExcisor.excise(Array(segment.samples[lo..<hi]), start: sliceStart, intervals: intervals)
            out.append(contentsOf: result.samples)
            excised.append(contentsOf: result.excised)
        }
        let windowGaps = gaps.compactMap { gap -> TimelineGap? in
            guard gap.end > from, gap.start < to else { return nil }
            return TimelineGap(start: max(gap.start, from), end: min(gap.end, to), reason: gap.reason)
        }
        let span = AudioSpan(samples: out, start: spanStart ?? from, gaps: windowGaps, muteRanges: MuteExcisor.merge(excised))

        // End the job and discard everything that belonged to it (including muted audio).
        activeJob = nil
        self.pressedAt = nil
        mutes = []
        reachedMaximum = false
        discard(before: to)
        trim()
        return span
    }

    /// Discards all buffered audio if `job` is active. Returns whether anything was cancelled.
    @discardableResult
    public mutating func cancel(_ job: JobID) -> Bool {
        guard activeJob == job else { return false }
        reset()
        return true
    }

    /// Drops all audio, gaps and job state.
    public mutating func reset() {
        for i in segments.indices {
            segments[i].samples.withUnsafeMutableBufferPointer { buffer in
                buffer.update(repeating: 0)
            }
        }
        segments = []
        gaps = []
        activeJob = nil
        pressedAt = nil
        mutes = []
        reachedMaximum = false
    }

    // MARK: Retention

    private mutating func trim() {
        let cutoff: HostTime
        if activeJob != nil, let pressedAt {
            cutoff = pressedAt.adding(seconds: -preRollSeconds)
        } else if let latest = latestTime {
            cutoff = latest.adding(seconds: -preRollSeconds)
        } else {
            return
        }
        discard(before: cutoff)
    }

    private mutating func discard(before cutoff: HostTime) {
        while let first = segments.first {
            if first.end <= cutoff {
                segments.removeFirst()
                continue
            }
            let k = SampleClock.clampedIndex(of: cutoff, origin: first.start, count: first.samples.count)
            if k > 0 {
                segments[0].samples.removeFirst(k)
                segments[0].start = SampleClock.time(ofIndex: k, origin: first.start)
            }
            break
        }
        gaps.removeAll { $0.end <= cutoff }
    }
}

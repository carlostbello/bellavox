import LVCore
import LVDSP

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
    public internal(set) var maxDictationSeconds: Double
    /// Contiguity tolerance when appending without an explicit segment break (~2 samples).
    public var contiguityToleranceSeconds: Double = 0.000_125

    public private(set) var segments: [Segment] = []
    public private(set) var gaps: [TimelineGap] = []
    public private(set) var activeJob: JobID?
    public private(set) var pressedAt: HostTime?
    public private(set) var mutes: [MuteInterval] = []
    /// True once audio beyond `pressedAt + maxDictationSeconds` was dropped for the active job.
    public private(set) var reachedMaximum = false
    private var voice = ReleaseVoiceTrack()
    private var missingReleaseAudio = false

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
        let limit = pressedAt.map { $0.adding(seconds: maxDictationSeconds) }
        var start = start
        var chunk = samples
        if let lastEnd = latestTime {
            if start < lastEnd {
                let discard = SampleClock.clampedIndex(of: lastEnd, origin: start, count: chunk.count)
                guard discard < chunk.count else { return 0 }
                start = SampleClock.time(ofIndex: discard, origin: start)
                chunk.removeFirst(discard)
            }
            let gap = start.seconds(since: lastEnd)
            if gap <= contiguityToleranceSeconds {
                start = lastEnd
            } else {
                // Hex src/dictation.rs pads short Bluetooth/input dropouts but keeps timing honest.
                if !gaps.contains(where: { $0.start <= lastEnd && $0.end >= start }) {
                    recordGap(TimelineGap(start: lastEnd, end: start, reason: .interrupted))
                }
                if gap <= 0.250 {
                    let count = SampleClock.index(of: min(start, limit ?? start), origin: lastEnd)
                    let silence = Array(repeating: Float.zero, count: count)
                    segments[segments.count - 1].samples.append(contentsOf: silence)
                    track(silence, start: lastEnd)
                    if limit.map({ start < $0 }) ?? true {
                        start = SampleClock.time(ofIndex: count, origin: lastEnd)
                    }
                } else {
                    voice = ReleaseVoiceTrack()
                }
            }
        }
        if let limit {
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

        track(chunk, start: start)
        if !startsSegment, let lastEnd = latestTime, start == lastEnd {
            segments[segments.count - 1].samples.append(contentsOf: chunk)
        } else {
            segments.append(Segment(start: start, samples: chunk))
        }
        trim()
        return level
    }

    public mutating func recordGap(_ gap: TimelineGap) {
        gaps.append(gap)
        if activeJob != nil, gap.end.seconds(since: gap.start) > 0.050 { missingReleaseAudio = true }
    }

    private mutating func track(_ samples: [Float], start: HostTime) {
        guard activeJob != nil else { return }
        if mutes.isEmpty {
            voice.append(samples, start: start)
        } else {
            // Keep release frame times through mute intervals without letting muted audio grow the tail.
            var audible = samples
            for interval in mutes {
                let lo = SampleClock.clampedIndex(of: interval.start, origin: start, count: audible.count)
                let hi = interval.end.map { SampleClock.clampedIndex(of: $0, origin: start, count: audible.count) } ?? audible.count
                if hi > lo { audible.replaceSubrange(lo..<hi, with: repeatElement(0, count: hi - lo)) }
            }
            voice.append(audible, start: start)
        }
    }

    /// Capture tail status. The wait bound includes only audio, before delivery grace.
    func releaseTail(at release: HostTime, baseSeconds: Double, stopCueEnd: HostTime? = nil) -> ReleaseVoiceTrack.Decision {
        if reachedMaximum { return .through(0) }
        if baseSeconds <= 0 { return .through(0) }
        return voice.releaseTail(at: release, capturedThrough: latestTime ?? release, base: baseSeconds,
                                 missingAudio: missingReleaseAudio, stopCueEnd: stopCueEnd)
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
        voice = ReleaseVoiceTrack()
        missingReleaseAudio = gaps.contains { $0.end.seconds(since: $0.start) > 0.050 }
        // The most recent contiguous segment carries the pre-roll and its floor.
        if let last = segments.last { voice.append(last.samples, start: last.start) }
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

    public func recentAudio(_ job: JobID, maximumSamples: Int) -> AudioSpan? {
        guard activeJob == job, let pressedAt, !isMuted, maximumSamples > 0,
              let segment = segments.last else { return nil }
        // Keep the timestamp mapping linear for live recognition. Start afresh after a mute
        // or a gap, including gaps that append() filled with silence inside this segment.
        let from = max(pressedAt, mutes.last?.end ?? pressedAt, gaps.lazy.map(\.end).max() ?? pressedAt)
        let count = segment.samples.count
        let lower = max(count - maximumSamples, SampleClock.clampedIndex(of: from, origin: segment.start, count: count))
        guard lower < count else { return nil }
        let start = SampleClock.time(ofIndex: lower, origin: segment.start)
        return AudioSpan(samples: Array(segment.samples[lower...]), start: start)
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
            let muted = MuteExcisor.mutedIndexRanges(count: hi - lo, start: sliceStart, intervals: intervals)
            // Hand off a single full, unmuted segment using Array's shared storage.
            if segments.count == 1, lo == 0, hi == segment.samples.count, muted.isEmpty {
                out = segment.samples
                break
            }
            // Copy audible slices directly into the result, without a full-size temporary.
            var cursor = lo
            for range in muted {
                out.append(contentsOf: segment.samples[cursor..<(lo + range.lowerBound)])
                cursor = lo + range.upperBound
                excised.append(MuteRange(
                    start: SampleClock.time(ofIndex: range.lowerBound, origin: sliceStart),
                    end: SampleClock.time(ofIndex: range.upperBound, origin: sliceStart)
                ))
            }
            out.append(contentsOf: segment.samples[cursor..<hi])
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
        voice = ReleaseVoiceTrack()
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
        voice = ReleaseVoiceTrack()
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

/// Release-tail tracking from Hex’s src/dictation/release_tail.rs.
struct ReleaseVoiceTrack: Sendable {
    enum Decision: Sendable, Equatable {
        case waiting(Double)
        case through(Double)
    }

    private static let frameSamples = SpeechFrames.frameSamples
    private static let frameSeconds = 0.020
    private static let historyFrames = 150
    private static let speechFrames = 5
    private static let speechGap = 2
    private static let quietFrames = 8
    private static let quietBeforeRelease = 3
    private static let minimumTail = 0.040
    private static let maximumTail = 0.600

    private var origin: HostTime?
    private var speech = SpeechFrames()
    private var frame: [Float] = []
    private var flags: [SpeechFrames.Level] = []
    private var first = 0
    private var heardSpeech = false

    mutating func append(_ samples: [Float], start: HostTime) {
        if origin == nil { origin = start }
        var remaining = samples[...]
        while !remaining.isEmpty {
            let take = min(remaining.count, Self.frameSamples - frame.count)
            frame.append(contentsOf: remaining.prefix(take))
            remaining = remaining.dropFirst(take)
            if frame.count == Self.frameSamples {
                let level = speech.classify(frame)
                flags.append(level)
                heardSpeech = heardSpeech || level.speech
                frame.removeAll(keepingCapacity: true)
                if flags.count > Self.historyFrames {
                    flags.removeFirst()
                    first += 1
                }
            }
        }
    }

    func releaseTail(at release: HostTime, capturedThrough through: HostTime, base: Double, missingAudio: Bool,
                     stopCueEnd: HostTime? = nil) -> Decision {
        guard let origin else { return .waiting(base) }
        let heard = first + flags.count
        let maximum = max(base, Self.maximumTail)
        let releasedFrame = frameIndex(release, origin: origin)
        let baseFrame = min(frameIndex(release.adding(seconds: base), origin: origin), heard)

        if heardSpeech, !missingAudio, releasedFrame > first {
            let quiet = (first..<releasedFrame).reversed().prefix(10).prefix(while: isQuiet).count
            if quiet >= Self.quietBeforeRelease {
                let tail = min(base, max(Self.minimumTail, base - Double(quiet) * Self.frameSeconds))
                let deadline = release.adding(seconds: tail)
                let end = frameIndex(deadline, origin: origin) + 1
                if through >= deadline, end <= heard, (releasedFrame..<end).allSatisfy(isQuiet) {
                    return .through(tail)
                }
            }
        }

        guard through >= release.adding(seconds: base) else { return .waiting(base) }
        let decisionFrame: Int
        if let stopCueEnd, stopCueEnd > release {
            // The cue was masked in capture. A word crossing the mask must continue after it
            // before the speech detector is allowed to extend the tail.
            let firstAfterCue = frameIndex(stopCueEnd, origin: origin) + 1
            decisionFrame = max(baseFrame, firstAfterCue + Self.speechFrames)
            guard talkingUntil(releasedFrame) || talkingUntil(baseFrame),
                  decisionFrame <= frameIndex(release.adding(seconds: maximum), origin: origin) else { return .through(base) }
            guard heard >= decisionFrame else { return .waiting(maximum) }
            guard talkingUntil(decisionFrame, since: firstAfterCue) else { return .through(base) }
        } else {
            decisionFrame = baseFrame
            guard talkingUntil(decisionFrame) else { return .through(base) }
        }

        var quiet = 0
        for index in decisionFrame..<heard {
            quiet = isSpeech(index) ? 0 : quiet + 1
            if quiet == Self.quietFrames {
                let end = SampleClock.time(ofIndex: (index + 1) * Self.frameSamples, origin: origin)
                return .through(min(maximum, max(base, end.seconds(since: release))))
            }
        }
        return through >= release.adding(seconds: maximum) ? .through(maximum) : .waiting(maximum)
    }

    private func frameIndex(_ time: HostTime, origin: HostTime) -> Int {
        // The frame containing the host time, rather than the first frame after it.
        guard time >= origin else { return 0 }
        return Int((time.nanos - origin.nanos) / 20_000_000)
    }

    private func isSpeech(_ index: Int) -> Bool {
        flags.indices.contains(index - first) && flags[index - first].speech
    }

    private func isQuiet(_ index: Int) -> Bool {
        flags.indices.contains(index - first) && flags[index - first].quiet
    }

    private func talkingUntil(_ end: Int, since start: Int = 0) -> Bool {
        let lowerBound = max(first, start)
        guard end > lowerBound else { return false }
        var speech = 0
        var gap = 0
        for index in (lowerBound..<end).reversed() {
            if isSpeech(index) {
                speech += 1
                gap = 0
                if speech >= Self.speechFrames { return true }
            } else {
                gap += 1
                if gap > Self.speechGap { return false }
            }
        }
        return false
    }
}

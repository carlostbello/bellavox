import LVCore
import LVTestSupport
import Testing
@testable import LVCapture

/// Drives the dictation buffer the way the consumer queue does: 10 ms canonical chunks on a
/// host-time timeline. Marker values make leaks of muted audio detectable bit-for-bit.
@Suite struct DictationTimelineTests {
    static let speech: Float = 0.25
    static let secret: Float = 0.75 // audio spoken while muted: must never appear

    let origin = HostTime(nanos: 100_000_000_000)
    let chunk = 160 // 10 ms at 16 kHz

    func at(_ seconds: Double) -> HostTime { origin.adding(seconds: seconds) }

    /// Feeds `[from, to)` seconds of audio; samples inside `secretWindows` get the secret marker.
    func feed(_ timeline: inout DictationTimeline, from: Double, to: Double, secretWindows: [(Double, Double)] = [], startsSegment: Bool = false) {
        var index = Int((from * 16_000).rounded())
        let end = Int((to * 16_000).rounded())
        var first = true
        while index < end {
            let n = min(chunk, end - index)
            let start = SampleClock.time(ofIndex: index, origin: origin)
            let samples: [Float] = (0..<n).map { k in
                let s = Double(index + k) / 16_000
                return secretWindows.contains { s >= $0.0 && s < $0.1 } ? Self.secret : Self.speech
            }
            timeline.append(samples, start: start, startsSegment: startsSegment && first)
            first = false
            index += n
        }
    }

    @Test func thirtyMinuteCaptureClipsAndExcisesMute() throws {
        let cap = 30 * 60
        let rate = CanonicalAudio.sampleRateInt
        let job = JobID()
        var timeline = DictationTimeline(preRollSeconds: 0, maxDictationSeconds: Double(cap))
        let audible = Array(repeating: Self.speech, count: rate)
        let muted = Array(repeating: Self.secret, count: rate)
        timeline.begin(job, pressedAt: origin)
        for second in 0...cap {
            let time = at(Double(second))
            if second == 700 { timeline.setMuted(true, at: time, job: job) }
            if second == 701 { timeline.setMuted(false, at: time, job: job) }
            timeline.append(second == 700 || second == cap ? muted : audible,
                            start: time, startsSegment: false)
        }

        #expect(timeline.reachedMaximum)
        #expect(timeline.bufferedSampleCount == cap * rate)
        let span = try timeline.finish(job, end: at(Double(cap + 1)))
        #expect(span.samples.count == (cap - 1) * rate)
        #expect(span.muteRanges == [MuteRange(start: at(700), end: at(701))])
        #expect(!span.samples.contains(Self.secret))
        #expect(timeline.bufferedSampleCount == 0)
    }

    @Test func idlePreRollIsBounded() {
        var tl = DictationTimeline(config: CaptureConfig(preRollSeconds: 0.4))
        feed(&tl, from: 0, to: 5)
        let buffered = Double(tl.bufferedSampleCount) / 16_000
        #expect(buffered <= 0.41)
        #expect(buffered >= 0.39)
    }

    @Test func liveSnapshotIsBoundedAndNeverCrossesMuteOrGap() throws {
        var timeline = DictationTimeline(config: CaptureConfig())
        let job = JobID()
        feed(&timeline, from: 0, to: 1)
        timeline.begin(job, pressedAt: at(1))
        feed(&timeline, from: 1, to: 1.5)
        #expect(timeline.recentAudio(job, maximumSamples: 16_000)?.start == at(1))
        #expect(timeline.recentAudio(job, maximumSamples: 1_600)?.start == at(1.4))
        #expect(timeline.recentAudio(JobID(), maximumSamples: 16_000) == nil)
        timeline.setMuted(true, at: at(1.5), job: job)
        feed(&timeline, from: 1.5, to: 2, secretWindows: [(1.5, 2)])
        #expect(timeline.recentAudio(job, maximumSamples: 16_000) == nil)
        timeline.setMuted(false, at: at(2), job: job)
        feed(&timeline, from: 2, to: 2.2)
        #expect(timeline.recentAudio(job, maximumSamples: 16_000)?.start == at(2))
        feed(&timeline, from: 2.3, to: 2.4)
        let recent = try #require(timeline.recentAudio(job, maximumSamples: 16_000))
        #expect(recent.start == at(2.3))
        #expect(recent.samples.count == 1_600)
        let final = try timeline.finish(job, end: at(2.4))
        #expect(final.start == at(0.6))
        #expect(!final.samples.contains(Self.secret))
        #expect(timeline.recentAudio(job, maximumSamples: 16_000) == nil)
    }

    @Test func finishSlicesPreRollThroughTail() throws {
        var tl = DictationTimeline(config: CaptureConfig(preRollSeconds: 0.4, releaseTailSeconds: 0.2))
        let job = JobID()
        feed(&tl, from: 0, to: 2)
        tl.begin(job, pressedAt: at(2))
        feed(&tl, from: 2, to: 4.5)
        let span = try tl.finish(job, end: at(4.2)) // release at 4.0 + 0.2 tail
        #expect(span.samples.count == Int(((4.2 - 1.6) * 16_000).rounded()))
        #expect(span.start == SampleClock.time(ofIndex: Int(1.6 * 16_000), origin: origin))
        #expect(span.muteRanges.isEmpty)
        #expect(tl.activeJob == nil)
    }

    @Test func mutedAudioNeverReachesTheSpan() throws {
        var tl = DictationTimeline(config: CaptureConfig())
        let job = JobID()
        feed(&tl, from: 0, to: 1)
        tl.begin(job, pressedAt: at(1))
        feed(&tl, from: 1, to: 2)
        let muted = tl.setMuted(true, at: at(2), job: job)
        #expect(muted)
        feed(&tl, from: 2, to: 3, secretWindows: [(2, 3)])
        let unmuted = tl.setMuted(false, at: at(3), job: job)
        #expect(unmuted)
        feed(&tl, from: 3, to: 4)
        let span = try tl.finish(job, end: at(4))
        #expect(!span.samples.contains(Self.secret))
        #expect(span.samples.count == Int(((4 - 0.6 - 1.0) * 16_000).rounded()))
        #expect(span.muteRanges == [MuteRange(start: at(2), end: at(3))])
    }

    @Test func openMuteAtFinishIsClosedAndExcised() throws {
        var tl = DictationTimeline(config: CaptureConfig())
        let job = JobID()
        tl.begin(job, pressedAt: at(0.5))
        feed(&tl, from: 0, to: 1.5)
        tl.setMuted(true, at: at(1.0), job: job)
        feed(&tl, from: 1.5, to: 2.0, secretWindows: [(1.5, 2.0)])
        let span = try tl.finish(job, end: at(2.0))
        #expect(!span.samples.contains(Self.secret))
        #expect(span.muteRanges.count == 1)
        #expect(span.muteRanges.first?.end == at(2.0))
    }

    @Test func mutedAudioDoesNotLeakIntoNextJobPreRoll() throws {
        var tl = DictationTimeline(config: CaptureConfig(preRollSeconds: 0.4))
        let first = JobID()
        tl.begin(first, pressedAt: at(0))
        feed(&tl, from: 0, to: 1)
        tl.setMuted(true, at: at(1), job: first)
        feed(&tl, from: 1, to: 2, secretWindows: [(1, 2)])
        _ = try tl.finish(first, end: at(2))
        // Rapid repeat: the next press comes 0.1 s later, so its pre-roll window overlaps the
        // first job's muted tail.
        let second = JobID()
        tl.begin(second, pressedAt: at(2.1))
        feed(&tl, from: 2, to: 3)
        let span = try tl.finish(second, end: at(3))
        #expect(!span.samples.contains(Self.secret))
    }

    @Test func meterReportsZeroWhileMuted() {
        var tl = DictationTimeline(config: CaptureConfig())
        let job = JobID()
        tl.begin(job, pressedAt: at(0))
        tl.setMuted(true, at: at(0), job: job)
        let level = tl.append([Float](repeating: Self.secret, count: 160), start: at(0.01), startsSegment: false)
        #expect(level == 0)
        tl.setMuted(false, at: at(0.02), job: job)
        let unmuted = tl.append([Float](repeating: Self.speech, count: 160), start: at(0.02), startsSegment: false)
        #expect(unmuted > 0)
    }

    @Test func cancelDiscardsEverything() {
        var tl = DictationTimeline(config: CaptureConfig())
        let job = JobID()
        feed(&tl, from: 0, to: 1)
        tl.begin(job, pressedAt: at(1))
        feed(&tl, from: 1, to: 2)
        let cancelled = tl.cancel(job)
        #expect(cancelled)
        #expect(tl.bufferedSampleCount == 0)
        #expect(throws: CaptureError.jobMismatch) { try tl.finish(job, end: at(2)) }
    }

    @Test func wrongJobIsRejected() {
        var tl = DictationTimeline(config: CaptureConfig())
        let job = JobID()
        tl.begin(job, pressedAt: at(0))
        let mutedOther = tl.setMuted(true, at: at(0.1), job: JobID())
        #expect(!mutedOther)
        let cancelledOther = tl.cancel(JobID())
        #expect(!cancelledOther)
        #expect(throws: CaptureError.jobMismatch) { try tl.finish(JobID(), end: at(1)) }
    }

    @Test func extendedCaptureIsBoundedAndClearsOnCancel() throws {
        var timeline = DictationTimeline(config: CaptureConfig())
        #expect(timeline.maxDictationSeconds == 300)
        timeline.maxDictationSeconds = 600
        let second = Array(repeating: Float(0.25), count: 16_000)
        for cancel in [false, true] {
            let job = JobID()
            timeline.begin(job, pressedAt: origin)
            for offset in 0...600 {
                timeline.append(second, start: at(Double(offset)), startsSegment: false)
            }
            #expect(timeline.reachedMaximum)
            #expect(timeline.bufferedSampleCount == 9_600_000)
            if cancel {
                let cancelled = timeline.cancel(job)
                #expect(cancelled)
            } else {
                let span = try timeline.finish(job, end: at(601))
                #expect(span.samples.count == 9_600_000)
                #expect(span.samples.last == 0.25)
            }
            #expect(timeline.bufferedSampleCount == 0)
        }
    }

    @Test func maxDurationClipsAudio() throws {
        var tl = DictationTimeline(config: CaptureConfig(preRollSeconds: 0, releaseTailSeconds: 0, maxDictationSeconds: 1))
        let job = JobID()
        tl.begin(job, pressedAt: at(0))
        feed(&tl, from: 0, to: 3)
        #expect(tl.reachedMaximum)
        let span = try tl.finish(job, end: at(3))
        #expect(span.samples.count == 16_000)
    }

    @Test func gapsSplitSegmentsAndAreReported() throws {
        var tl = DictationTimeline(config: CaptureConfig(preRollSeconds: 0))
        let job = JobID()
        tl.begin(job, pressedAt: at(0))
        feed(&tl, from: 0, to: 1)
        tl.recordGap(TimelineGap(start: at(1), end: at(1.5), reason: .deviceChanged))
        feed(&tl, from: 1.5, to: 2, startsSegment: true)
        #expect(tl.segments.count == 2)
        let span = try tl.finish(job, end: at(2))
        #expect(span.samples.count == 24_000) // the gap is not stretched or zero-filled
        #expect(span.gaps == [TimelineGap(start: at(1), end: at(1.5), reason: .deviceChanged)])
    }
}

@Suite struct DictationDropoutAndTailTests {
    let origin = HostTime(nanos: 10_000_000_000)
    func at(_ seconds: Double) -> HostTime { origin.adding(seconds: seconds) }

    @Test(arguments: [0.01, 0.15, 0.25])
    func padsShortGapsAndTrimsOverlappingBlocks(gap: Double) throws {
        var timeline = DictationTimeline(preRollSeconds: 0, maxDictationSeconds: 3)
        let job = JobID()
        timeline.begin(job, pressedAt: origin)
        timeline.append(Array(repeating: 1, count: 1_600), start: origin, startsSegment: false)
        let resume = at(0.1 + gap)
        timeline.append(Array(repeating: 2, count: 1_600), start: resume, startsSegment: true)
        timeline.append(Array(repeating: 3, count: 1_600), start: at(0.15 + gap), startsSegment: true)
        let span = try timeline.finish(job, end: at(1))
        let padding = Int((gap * 16_000).rounded())
        let expected: [Float] = Array(repeating: 1, count: 1_600) + Array(repeating: 0, count: padding)
            + Array(repeating: 2, count: 1_600) + Array(repeating: 3, count: 800)
        #expect(span.samples == expected)
        #expect(span.gaps == [TimelineGap(start: at(0.1), end: resume, reason: .interrupted)])
    }

    @Test func overlapWhollyContainedInThePreviousBlockDoesNotAdvanceTheTimeline() throws {
        var timeline = DictationTimeline(preRollSeconds: 0, maxDictationSeconds: 3)
        let job = JobID()
        timeline.begin(job, pressedAt: origin)
        let original: [Float] = Array(repeating: 1, count: 2_000)
        timeline.append(original, start: origin, startsSegment: false)
        timeline.append(Array(repeating: 2, count: 800), start: at(0.025), startsSegment: true)
        #expect(timeline.latestTime == at(0.125))
        #expect(try timeline.finish(job, end: at(1)).samples == original)
    }

    @Test func voiceThroughReleaseKeepsTheLastWordAndFinishesAfterSilence() throws {
        var timeline = DictationTimeline(preRollSeconds: 0, maxDictationSeconds: 3)
        let job = JobID()
        timeline.begin(job, pressedAt: origin)
        timeline.append(Signals.silence(seconds: 0.2), start: origin, startsSegment: false)
        timeline.append(Signals.sine(frequency: 200, seconds: 1.02, amplitude: 0.05), start: at(0.2), startsSegment: false)
        #expect(timeline.releaseTail(at: at(1), baseSeconds: 0.2) == .waiting(0.6))
        timeline.append(Signals.sine(frequency: 200, seconds: 0.14, amplitude: 0.005), start: at(1.22), startsSegment: false)
        timeline.append(Signals.silence(seconds: 0.18), start: at(1.36), startsSegment: false)
        let decision = timeline.releaseTail(at: at(1), baseSeconds: 0.2)
        guard case .through(let tail) = decision else {
            Issue.record("The tail did not settle after 160 ms of quiet")
            return
        }
        #expect(abs(tail - 0.52) < 0.000_01)
        #expect(try timeline.finish(job, end: at(1 + tail)).samples.count == 24_320)
    }

    @Test func quietTailShortensOnlyAfterFreshFramesHaveArrived() {
        var timeline = DictationTimeline(preRollSeconds: 0, maxDictationSeconds: 3)
        timeline.begin(JobID(), pressedAt: origin)
        timeline.append(Signals.silence(seconds: 0.2), start: origin, startsSegment: false)
        timeline.append(Signals.sine(frequency: 200, seconds: 0.4), start: at(0.2), startsSegment: false)
        timeline.append(Signals.silence(seconds: 0.44), start: at(0.6), startsSegment: false)
        #expect(timeline.releaseTail(at: at(1), baseSeconds: 0.2) == .waiting(0.2))
        timeline.append(Signals.silence(seconds: 0.02), start: at(1.04), startsSegment: false)
        #expect(timeline.releaseTail(at: at(1), baseSeconds: 0.2) == .through(0.04))
    }

    @Test func releaseThroughStopCueChecksForSpeechAfterTheCue() {
        var timeline = DictationTimeline(preRollSeconds: 0, maxDictationSeconds: 3)
        timeline.begin(JobID(), pressedAt: origin)
        timeline.append(Signals.silence(seconds: 0.2), start: origin, startsSegment: false)
        timeline.append(Signals.sine(frequency: 200, seconds: 0.8), start: at(0.2), startsSegment: false)
        timeline.append(Signals.silence(seconds: 0.26), start: at(1), startsSegment: false)
        #expect(timeline.releaseTail(at: at(1), baseSeconds: 0.2, stopCueEnd: at(1.26)) == .waiting(0.6))
        var continuing = timeline
        timeline.append(Signals.silence(seconds: 0.12), start: at(1.26), startsSegment: false)
        #expect(timeline.releaseTail(at: at(1), baseSeconds: 0.2, stopCueEnd: at(1.26)) == .through(0.2))
        continuing.append(Signals.sine(frequency: 200, seconds: 0.34), start: at(1.26), startsSegment: false)
        #expect(continuing.releaseTail(at: at(1), baseSeconds: 0.2, stopCueEnd: at(1.26)) == .through(0.6))
    }

    @Test func continuousSpeechCapsAtSixHundredMilliseconds() {
        var timeline = DictationTimeline(preRollSeconds: 0, maxDictationSeconds: 3)
        timeline.begin(JobID(), pressedAt: origin)
        timeline.append(Signals.silence(seconds: 0.2), start: origin, startsSegment: false)
        timeline.append(Signals.sine(frequency: 200, seconds: 1.4), start: at(0.2), startsSegment: false)
        #expect(timeline.releaseTail(at: at(1), baseSeconds: 0.2) == .through(0.6))
    }
}

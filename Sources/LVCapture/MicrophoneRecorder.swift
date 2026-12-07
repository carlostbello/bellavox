import os
import AVFAudio
import Foundation
import LVCore

/// Dictation microphone capture: `AVAudioEngine` input tap -> SPSC ring -> consumer queue
/// (resample to 16 kHz, rolling pre-roll, mute excision) -> `AudioSpan`.
///
/// Threading: the tap block only writes into the ring. A serial consumer queue drains it every
/// 10 ms and owns the resampler and the `DictationTimeline`. This actor owns the engine and the
/// job identity. `currentLevel()` is a lock-free atomic read.
public actor MicrophoneRecorder: DictationRecording {
    private let config: CaptureConfig
    private let clock: any HostClock
    private nonisolated let meter: LevelMeter
    private let processor: DictationProcessor
    private var host: MicrophoneEngineHost?
    private var configurationObserver: (any NSObjectProtocol)?
    private var currentJob: JobID?
    private var jobPressedAt: HostTime?

    public init(config: CaptureConfig = CaptureConfig(), clock: any HostClock = SystemHostClock()) {
        self.config = config
        self.clock = clock
        let meter = LevelMeter()
        self.meter = meter
        self.processor = DictationProcessor(config: config, clock: clock, meter: meter)
    }

    // MARK: DictationRecording

    public func prewarm() async throws {
        guard host == nil else { return }
        try await MicrophoneEngineHost.ensureMicrophonePermission()
        guard host == nil else { return } // re-check after the suspension
        try await startEngine()
    }

    public func idle() async {
        stopEngine()
        currentJob = nil
        jobPressedAt = nil
        await processor.run { $0.detachAndReset() }
        meter.set(0)
    }

    public func begin(_ job: JobID, pressedAt: HostTime) async throws {
        // Reserve before suspending; a cancel or newer begin during prewarm wins (Neon review 4, #5).
        currentJob = job
        jobPressedAt = pressedAt
        if host == nil {
            do {
                try await prewarm()
            } catch {
                if currentJob == job { currentJob = nil; jobPressedAt = nil }
                throw error
            }
        }
        guard currentJob == job else { throw CaptureError.jobMismatch }
        await processor.run { $0.begin(job, pressedAt: pressedAt) }
        LVLog.capture.info("dictation capture began job=\(job.description, privacy: .public)")
    }

    public func setMuted(_ muted: Bool, at: HostTime, job: JobID) async {
        guard currentJob == job else { return }
        await processor.run { $0.setMuted(muted, at: at, job: job) }
    }

    public func finish(_ job: JobID, releasedAt: HostTime) async throws -> AudioSpan {
        guard currentJob == job, let pressedAt = jobPressedAt else { throw CaptureError.jobMismatch }
        let limit = pressedAt.adding(seconds: config.maxDictationSeconds)
        let base = config.releaseTailSeconds
        var tail = base
        let started = ContinuousClock.now
        while host != nil, currentJob == job, !Task.isCancelled {
            let decision = await processor.run { p in
                p.drain()
                return p.releaseTail(at: releasedAt, baseSeconds: base)
            }
            switch decision {
            case .through(let seconds): tail = seconds
            case .waiting(let bound): tail = bound
            }
            if case .through = decision { break }
            let elapsed = started.duration(to: .now)
            if elapsed >= .seconds(tail + 0.1) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let end = min(releasedAt.adding(seconds: tail), limit)
        // The actor may have been re-entered (cancel / a new begin) while waiting.
        guard currentJob == job else { throw CaptureError.jobMismatch }
        try Task.checkCancellation()
        let hadEngine = host != nil
        let span = try await processor.perform { p in
            p.drain()
            return try p.finish(job, end: end)
        }
        currentJob = nil
        jobPressedAt = nil
        if span.isEmpty && !hadEngine { throw CaptureError.notRecording }
        LVLog.capture.info("dictation capture finished job=\(job.description, privacy: .public) samples=\(span.samples.count, privacy: .public) muted=\(span.muteRanges.count, privacy: .public) gaps=\(span.gaps.count, privacy: .public)")
        return span
    }

    public func cancel(_ job: JobID) async {
        guard currentJob == job else { return }
        currentJob = nil
        jobPressedAt = nil
        await processor.run { $0.cancel(job) }
        meter.set(0)
        LVLog.capture.info("dictation capture cancelled job=\(job.description, privacy: .public)")
    }

    public nonisolated func currentLevel() -> Float {
        meter.value
    }

    /// True when the active job hit `maxDictationSeconds` and later audio is being dropped.
    public func reachedMaximumDuration() async -> Bool {
        await processor.run { $0.reachedMaximum }
    }

    // MARK: Engine lifecycle

    private func startEngine() async throws {
        let newHost = MicrophoneEngineHost()
        let ring = try newHost.start()
        host = newHost
        await processor.run { $0.attach(ring) }
        // idle() may have stopped this engine while we were attaching: do not observe a dead engine.
        guard host === newHost else { return }
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newHost.engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.handleConfigurationChange() }
        }
    }

    private func stopEngine() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        configurationObserver = nil
        host?.stop()
        host = nil
    }

    /// Device switch (e.g. AirPods 48 kHz <-> 16 kHz HFP): rebuild the engine. The consumer's
    /// assembler sees the host-time jump / rate change and records a `TimelineGap` instead of
    /// stretching timestamps. A job in progress keeps its audio.
    private func handleConfigurationChange() async {
        guard host != nil else { return }
        LVLog.capture.info("input configuration changed; restarting microphone engine")
        stopEngine()
        do {
            try await startEngine()
        } catch {
            let now = clock.now()
            await processor.run { $0.recordGap(TimelineGap(start: now, end: now, reason: .deviceChanged)) }
            LVLog.capture.error("microphone restart failed code=\((error as NSError).code, privacy: .public)")
        }
    }
}

/// Consumer side of dictation capture. All methods except `run`/`perform` must execute on
/// `queue`; `run`/`perform` hop there.
final class DictationProcessor: @unchecked Sendable {
    let queue = DispatchQueue(label: "app.localvoice.capture.dictation", qos: .userInitiated)
    private var timer: (any DispatchSourceTimer)?
    private var ring: StampedSampleRing?
    private let assembler = CanonicalStreamAssembler()
    private var timeline: DictationTimeline
    private let clock: any HostClock
    private let meter: LevelMeter

    init(config: CaptureConfig, clock: any HostClock, meter: LevelMeter) {
        self.timeline = DictationTimeline(config: config)
        assembler.discontinuityTolerance = 0.002
        self.clock = clock
        self.meter = meter
    }

    deinit {
        timer?.cancel()
    }

    func run<T: Sendable>(_ body: @escaping @Sendable (DictationProcessor) -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: body(self)) }
        }
    }

    func perform<T: Sendable>(_ body: @escaping @Sendable (DictationProcessor) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body(self) }) }
        }
    }

    // MARK: On `queue`

    func releaseTail(at time: HostTime, baseSeconds: Double) -> ReleaseVoiceTrack.Decision {
        timeline.releaseTail(at: time, baseSeconds: baseSeconds)
    }
    var reachedMaximum: Bool { timeline.reachedMaximum }

    func attach(_ newRing: StampedSampleRing) {
        drain() // finish whatever the previous producer left
        ring = newRing
        if timer == nil {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10), leeway: .milliseconds(4))
            t.setEventHandler { [weak self] in self?.drain() }
            t.resume()
            timer = t
        }
    }

    func detachAndReset() {
        timer?.cancel()
        timer = nil
        ring = nil
        assembler.reset()
        timeline.reset()
    }

    func drain() {
        guard let ring else { return }
        do {
            let events = try assembler.drain(ring, now: clock.now())
            for event in events {
                switch event {
                case .samples(let samples, let start, let startsSegment):
                    meter.set(timeline.append(samples, start: start, startsSegment: startsSegment))
                case .gap(let gap):
                    timeline.recordGap(gap)
                }
            }
        } catch {
            LVLog.capture.error("dictation resampler failed; resetting converter")
            assembler.reset()
        }
    }

    func begin(_ job: JobID, pressedAt: HostTime) {
        drain()
        timeline.begin(job, pressedAt: pressedAt)
    }

    func setMuted(_ muted: Bool, at: HostTime, job: JobID) {
        timeline.setMuted(muted, at: at, job: job)
        if muted { meter.set(0) }
    }

    func finish(_ job: JobID, end: HostTime) throws -> AudioSpan {
        try timeline.finish(job, end: end)
    }

    func cancel(_ job: JobID) {
        timeline.cancel(job)
    }

    func recordGap(_ gap: TimelineGap) {
        timeline.recordGap(gap)
    }
}

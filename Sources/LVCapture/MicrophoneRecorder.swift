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
    private var idleGeneration: UInt64 = 0
    private var rebuildBudget = EngineRebuildBudget()
    private var currentJob: JobID?
    private var jobPressedAt: HostTime?
    private var extended = false
    private var jobLimit: HostTime?
    private var selection = MicrophoneSelection()
    private var releaseWhileIdle = false
    private var devices: MicrophoneDevices?
    private let feedback: (any DictationFeedback)?

    public init(config: CaptureConfig = CaptureConfig(), clock: any HostClock = SystemHostClock(),
                feedback: (any DictationFeedback)? = nil) {
        self.feedback = feedback
        self.config = config
        self.clock = clock
        let meter = LevelMeter()
        self.meter = meter
        self.processor = DictationProcessor(config: config, clock: clock, meter: meter, feedback: feedback)
    }

    public func configure(selection: MicrophoneSelection, releaseWhileIdle: Bool, extended: Bool = false) async {
        self.extended = extended
        self.selection = selection
        self.releaseWhileIdle = releaseWhileIdle
        await refreshIdleMicrophone()
    }

    public func routeChanged(_ devices: MicrophoneDevices) async {
        self.devices = devices
        if devices.serviceRestarted, let host {
            await handleConfigurationChange(hostID: host.id, forceRebuild: true)
        } else if currentJob != nil, let host, let device = host.device,
           !devices.inputs.contains(where: { $0.audioID == device.audioID && !devices.isOffWithLidClosed($0) }) {
            await handleConfigurationChange(hostID: host.id)
        } else {
            await refreshIdleMicrophone()
        }
    }

    public func refreshIdleMicrophone() async {
        switch MicrophoneIdlePolicy.action(isCapturing: currentJob != nil, releaseWhileIdle: releaseWhileIdle,
                                          authorized: MicrophoneEngineHost.microphoneAuthorized) {
        case .keepRecording:
            return
        case .release:
            if host != nil { await idle() }
        case .keepReady:
            let input = resolvedInput()
            if let host, host.device == input { return }
            stopEngine()
            if input != nil {
                do {
                    try await startEngine(on: input, resetTimeline: true)
                } catch {
                    LVLog.capture.error("mic prewarm failed code=\((error as NSError).code, privacy: .public)")
                    await processor.run { $0.detachAndReset() }
                }
            } else {
                await processor.run { $0.detachAndReset() }
            }
        }
    }

    // MARK: DictationRecording

    public func prewarm() async throws {
        guard !releaseWhileIdle, currentJob == nil, host == nil else { return }
        let requested = idleGeneration
        try await MicrophoneEngineHost.ensureMicrophonePermission()
        guard requested == idleGeneration, !releaseWhileIdle, currentJob == nil, host == nil else { return }
        try Task.checkCancellation()
        try await startEngine(on: resolvedInput())
    }

    public func idle() async {
        idleGeneration &+= 1
        stopEngine()
        currentJob = nil
        jobPressedAt = nil
        await processor.run { $0.detachAndReset() }
    }

    public func begin(_ job: JobID, pressedAt: HostTime) async throws {
        try await begin(job, pressedAt: pressedAt, provisional: false)
    }

    public func begin(_ job: JobID, pressedAt: HostTime, provisional: Bool) async throws {
        // Reserve before suspending; only a still-current begin may open the input.
        currentJob = job
        jobPressedAt = pressedAt
        let duration = extended ? 30 * 60 : config.maxDictationSeconds
        jobLimit = pressedAt.adding(seconds: duration)
        let wasWarm = host?.ready == true
        if !wasWarm, host != nil { stopEngine() }
        do {
            if !wasWarm {
                try await MicrophoneEngineHost.ensureMicrophonePermission()
                guard currentJob == job else { throw CaptureError.jobMismatch }
                try Task.checkCancellation()
                devices = .current()
                try await startEngine(on: resolvedInput(), resetTimeline: true)
            }
            guard currentJob == job else { throw CaptureError.jobMismatch }
            await processor.run { $0.begin(job, pressedAt: pressedAt, warm: wasWarm, provisional: provisional, duration: duration) }
        } catch {
            await cancel(job)
            throw error
        }
        LVLog.capture.info("dictation capture began job=\(job.description, privacy: .public)")
    }

    public func recordingDeadline(_ job: JobID) -> HostTime? {
        currentJob == job ? jobLimit : nil
    }

    public func markIntentional(_ job: JobID) async {
        guard currentJob == job else { return }
        await processor.run { $0.markIntentional(job) }
    }

    public func setMuted(_ muted: Bool, at: HostTime, job: JobID) async {
        guard currentJob == job else { return }
        await processor.run { $0.setMuted(muted, at: at, job: job) }
    }

    public func finish(_ job: JobID, releasedAt: HostTime) async throws -> AudioSpan {
        try await finish(job, at: releasedAt, baseTail: config.releaseTailSeconds)
    }

    public func finishImmediately(_ job: JobID, at end: HostTime) async throws -> AudioSpan {
        try await finish(job, at: end, baseTail: 0)
    }

    public func recentAudio(_ job: JobID, maximumSamples: Int) async -> AudioSpan? {
        guard currentJob == job else { return nil }
        let span = await processor.run { p in
            p.drain()
            return p.recentAudio(job, maximumSamples: maximumSamples)
        }
        return currentJob == job ? span : nil
    }

    private func finish(_ job: JobID, at releasedAt: HostTime, baseTail: Double) async throws -> AudioSpan {
        guard currentJob == job, let pressedAt = jobPressedAt else { throw CaptureError.jobMismatch }
        do {
            return try await finishCapture(job, pressedAt: pressedAt, releasedAt: releasedAt, base: baseTail)
        } catch {
            await cancel(job)
            throw error
        }
    }

    private func finishCapture(_ job: JobID, pressedAt: HostTime, releasedAt: HostTime, base: Double) async throws -> AudioSpan {
        let bluetoothTeardown = host?.device?.transport == .bluetooth && releaseWhileIdle
        let announce = await processor.run { $0.beginRelease(job, at: releasedAt, playStop: !bluetoothTeardown) }
        let limit = jobLimit ?? pressedAt.adding(seconds: config.maxDictationSeconds)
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
        guard currentJob == job else { throw CaptureError.jobMismatch }
        currentJob = nil
        jobPressedAt = nil
        await refreshIdleMicrophone()
        if announce && bluetoothTeardown { feedback?.play(.stop, job: job) }
        if span.isEmpty && !hadEngine { throw CaptureError.notRecording }
        LVLog.capture.info("dictation capture finished job=\(job.description, privacy: .public) samples=\(span.samples.count, privacy: .public) muted=\(span.muteRanges.count, privacy: .public) gaps=\(span.gaps.count, privacy: .public)")
        return span
    }

    public func cancel(_ job: JobID) async {
        guard currentJob == job else { return }
        currentJob = nil
        jobPressedAt = nil
        if releaseWhileIdle { stopEngine() }
        let reset = host == nil
        await processor.run {
            $0.cancel(job)
            if reset { $0.detachAndReset() }
        }
        if !reset { await refreshIdleMicrophone() }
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

    private func resolvedInput() -> MicrophoneDevice? {
        (devices ?? .current()).resolve(selection).input
    }

    private func startEngine(on input: MicrophoneDevice?, resetTimeline: Bool = false) async throws {
        stopEngine()
        let newHost = MicrophoneEngineHost()
        let ring = try newHost.start(device: input)
        host = newHost
        await processor.run {
            if resetTimeline { $0.detachAndReset() }
            $0.attach(ring)
        }
        // idle() may have stopped this engine while we were attaching: do not observe a dead engine.
        guard host === newHost else { return }
        newHost.observeChanges { [weak self] identity in
            guard let self else { return }
            Task { await self.handleConfigurationChange(hostID: identity) }
        }
    }

    private func stopEngine() {
        host?.stop()
        host = nil
    }

    /// Device switch (e.g. AirPods 48 kHz <-> 16 kHz HFP): rebuild the engine. The consumer's
    /// assembler sees the host-time jump / rate change and records a `TimelineGap` instead of
    /// stretching timestamps. A job in progress keeps its audio.
    private func handleConfigurationChange(hostID: UUID, forceRebuild: Bool = false) async {
        guard let host, host.id == hostID else { return }
        devices = .current()
        // Same microphone: restart this engine in place. Rebuilding re-selects the device, which
        // itself posts a configuration change (see MicrophoneEngineHost.restartInPlace).
        if !forceRebuild, let device = host.device, let input = resolvedInput(), device == input {
            do {
                guard let ring = try host.restartInPlace() else { return }
                let idle = currentJob == nil
                // Like a rebuild: the assembler sees the new ring's time jump as a gap mid-job.
                await processor.run {
                    if idle { $0.detachAndReset() }
                    $0.attach(ring)
                }
                return
            } catch {
                LVLog.capture.error("microphone in-place restart failed code=\((error as NSError).code, privacy: .public)")
            }
        }
        guard rebuildBudget.allow(at: clock.now()) else {
            LVLog.capture.error("microphone kept changing configuration; stopped restarting it")
            stopEngine()
            return
        }
        if currentJob == nil {
            stopEngine()
            await refreshIdleMicrophone()
            return
        }
        LVLog.capture.info("input configuration changed; restarting microphone engine")
        stopEngine()
        let job = currentJob
        let outcome = await SystemRestartBackoff.microphone.run(
            shouldContinue: { self.currentJob == job && self.host == nil },
            attempt: {
                self.devices = .current()
                try await self.startEngine(on: self.resolvedInput())
            }
        )
        if case .failed(let error, _) = outcome {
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
    private let feedback: (any DictationFeedback)?
    private var coldStart: (job: JobID, eligibleAt: HostTime)?
    private var cueWindows: [Range<HostTime>] = []
    private var intentional = false
    private var stopCueEnd: HostTime?

    init(config: CaptureConfig, clock: any HostClock, meter: LevelMeter, feedback: (any DictationFeedback)?) {
        self.feedback = feedback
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
        timeline.releaseTail(at: time, baseSeconds: baseSeconds, stopCueEnd: stopCueEnd)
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
        if let job = timeline.activeJob { feedback?.retractStart(for: job) }
        timeline.reset()
        coldStart = nil
        meter.set(0)
    }

    func drain() {
        guard let ring else { return }
        do {
            let events = try assembler.drain(ring, now: clock.now())
            for event in events {
                switch event {
                case .samples(let samples, let start, let startsSegment):
                    cueWindows.removeAll { $0.upperBound <= start }
                    var audible = samples
                    for window in cueWindows {
                        let lo = SampleClock.clampedIndex(of: window.lowerBound, origin: start, count: audible.count)
                        let hi = SampleClock.clampedIndex(of: window.upperBound, origin: start, count: audible.count)
                        if lo < hi { audible.replaceSubrange(lo..<hi, with: repeatElement(0, count: hi - lo)) }
                    }
                    meter.set(timeline.append(audible, start: start, startsSegment: startsSegment))
                    playColdStartIfReady()
                case .gap(let gap):
                    timeline.recordGap(gap)
                }
            }
        } catch {
            LVLog.capture.error("dictation resampler failed; resetting converter")
            assembler.reset()
        }
    }

    func begin(_ job: JobID, pressedAt: HostTime, warm: Bool, provisional: Bool, duration: Double) {
        coldStart = nil
        drain()
        timeline.maxDictationSeconds = duration
        timeline.begin(job, pressedAt: pressedAt)
        intentional = !provisional
        stopCueEnd = nil
        if warm {
            playCaptureCue(.start, job: job, provisional: provisional)
        } else {
            coldStart = (job, pressedAt.adding(seconds: provisional ? 0.300 : 0))
            playColdStartIfReady()
        }
    }

    func markIntentional(_ job: JobID) {
        guard timeline.activeJob == job else { return }
        intentional = true
        playColdStartIfReady()
    }

    private func playColdStartIfReady() {
        guard let pending = coldStart, let through = timeline.latestTime,
              intentional || through >= pending.eligibleAt else { return }
        coldStart = nil
        playCaptureCue(.start, job: pending.job)
    }

    func beginRelease(_ job: JobID, at release: HostTime, playStop: Bool) -> Bool {
        guard timeline.activeJob == job, let pressedAt = timeline.pressedAt else { return false }
        coldStart = nil
        drain()
        let announce = timeline.latestTime != nil && (intentional || release.seconds(since: pressedAt) >= 0.300)
        if announce && playStop {
            playCaptureCue(.stop, job: job)
        } else if !announce {
            feedback?.retractStart(for: job)
        }
        return announce
    }

    private func playCaptureCue(_ cue: DictationCue, job: JobID, provisional: Bool = false) {
        feedback?.playCaptureCue(cue, job: job, provisional: provisional) { [weak self] window in
            guard let self else { return }
            self.queue.async {
                self.cueWindows.append(window)
                if cue == .stop, self.timeline.activeJob == job { self.stopCueEnd = window.upperBound }
            }
        }
    }

    func setMuted(_ muted: Bool, at: HostTime, job: JobID) {
        timeline.setMuted(muted, at: at, job: job)
        if muted { meter.set(0) }
    }

    func finish(_ job: JobID, end: HostTime) throws -> AudioSpan {
        try timeline.finish(job, end: end)
    }

    func recentAudio(_ job: JobID, maximumSamples: Int) -> AudioSpan? {
        timeline.recentAudio(job, maximumSamples: maximumSamples)
    }

    func cancel(_ job: JobID) {
        if coldStart?.job == job { coldStart = nil }
        feedback?.retractStart(for: job)
        if timeline.cancel(job) { meter.set(0) }
    }

    func recordGap(_ gap: TimelineGap) {
        timeline.recordGap(gap)
    }
}

/// Safety net for engine rebuilds after configuration changes: a real device switch needs one
/// or two, while a device that keeps reporting changes must not restart the mic forever.
struct EngineRebuildBudget: Sendable {
    static let window = 5.0
    static let limit = 4
    private var recent: [HostTime] = []

    mutating func allow(at now: HostTime) -> Bool {
        recent.removeAll { now.seconds(since: $0) > Self.window }
        guard recent.count < Self.limit else { return false }
        recent.append(now)
        return true
    }
}

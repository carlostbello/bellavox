import os
import AVFAudio
import CoreAudio
import Foundation
import LVCore

/// Meeting capture: microphone (its own `AVAudioEngine`) and system audio (Core Audio process
/// tap) as independent sources on one host-time timeline, each resampled to canonical 16 kHz
/// mono and emitted as `SourcedCaptureEvent`s.
///
/// A source that fails to start yields `.failed(...)` for that source; the other continues
/// (e.g. mic-only when the tap cannot be created).
///
/// - System audio scope: `SystemAudioScope` selects everything (default), specific processes
///   (one call app) or one output device. Changing it mid-meeting rebuilds the tap in place.
/// - Silence refresh: sustained digital silence on the system track (`DigitalSilenceMonitor`)
///   rebuilds the tap in place, make-before-break: the new tap is running before the old one is
///   stopped, so no audio is dropped (any overlap is trimmed by track placement).
/// - Microphone mute: `setMicMuted(_:)` zeroes microphone samples from the mute instant on
///   (sample-accurate, `MeetingMuteGate`) while the system track keeps recording and the
///   timeline stays continuous.
/// - Bounded stream: events are buffered up to `eventBufferCapacity` (`MeetingEventSink`). A
///   consumer that falls behind (slow disk) loses the newest audio, which is reported per source
///   as an explicit `TimelineGap(reason: .overflow)` instead of growing memory without bound.
/// - Sample-rate changes: the tap listens for nominal-rate changes on its clock device (e.g. a
///   Bluetooth headset switching A2DP -> HFP mid-call) and is rebuilt break-before-make, so
///   blocks are never stamped with a stale rate.
public actor MeetingCaptureEngine: MeetingCapturing, MeetingMicrophoneMuting {
    private enum SystemRefresh: Equatable {
        /// Default output changed (or its nominal sample rate did): the old tap is dead or
        /// mis-stamped; rebuild break-before-make.
        case deviceChanged
        /// Silence or scope change: rebuild make-before-break.
        case inPlace

        func merged(with other: SystemRefresh?) -> SystemRefresh {
            (self == .deviceChanged || other == .deviceChanged) ? .deviceChanged : .inPlace
        }
    }

    private let clock: any HostClock
    private var sink: MeetingEventSink?
    /// Maximum buffered capture events before overflow gaps are recorded.
    public nonisolated let eventBufferCapacity: Int
    public static let defaultEventBufferCapacity = MeetingEventSink.defaultCapacity
    private var micHost: MicrophoneEngineHost?
    private var microphoneSelection = MicrophoneSelection()
    private var meetingMicrophoneSelection = MicrophoneSelection()
    private var micPipeline: MeetingSourcePipeline?
    private var micRebuildBudget = EngineRebuildBudget()
    private var systemTap: SystemAudioTap?
    private var startingCapture = false
    private var attachingTapID: UUID?
    private var attachingRateChanged = false
    private var systemPipeline: MeetingSourcePipeline?
    private var outputListener: DefaultOutputListenerToken?
    /// Incremented by start() and stop(); a device-change restart that resumes after a newer
    /// start/stop discards the producer it built instead of storing it (Neon re-review #4).
    private var generation: UInt64 = 0
    private var restartingGeneration: UInt64?
    private var pendingSystemRefresh: SystemRefresh?
    private let halQueue = DispatchQueue(label: "app.localvoice.capture.hal")

    /// Scope of the system-audio tap (applies to the next tap built).
    public private(set) var systemAudioScope: SystemAudioScope
    public let silenceRefreshPolicy: DigitalSilenceMonitor.Policy
    /// Microphone mute state, applied on the capture queue.
    private var micMuteGate = MeetingMuteGate()
    public nonisolated let dictationExclusion = DictationExclusion()
    /// Number of in-place system tap refreshes in the current session (diagnostics/tests).
    public private(set) var systemTapRefreshCount = 0

    public init() {
        self.init(clock: SystemHostClock(), systemAudioScope: .everything)
    }

    public init(clock: any HostClock) {
        self.init(clock: clock, systemAudioScope: .everything)
    }

    public init(
        clock: any HostClock = SystemHostClock(),
        systemAudioScope: SystemAudioScope,
        silenceRefresh: DigitalSilenceMonitor.Policy = DigitalSilenceMonitor.Policy(),
        eventBufferCapacity: Int = MeetingCaptureEngine.defaultEventBufferCapacity
    ) {
        self.clock = clock
        self.systemAudioScope = systemAudioScope
        self.silenceRefreshPolicy = silenceRefresh
        self.eventBufferCapacity = max(1, eventBufferCapacity)
    }

    deinit {
        if let outputListener { SystemAudioTap.removeDefaultOutputListener(outputListener) }
        sink?.finish()
    }

    public func configureMicrophone(_ selection: MicrophoneSelection) {
        microphoneSelection = selection
    }

    public func microphoneRouteChanged(_ devices: MicrophoneDevices) async {
        let gen = generation
        if let host = micHost, let device = host.device, !devices.canReuse(device, selection: meetingMicrophoneSelection) {
            await restartMicrophone(hostID: host.id, forceRebuild: devices.serviceRestarted)
        }
        if devices.serviceRestarted, gen == generation, systemPipeline != nil {
            if let outputListener { SystemAudioTap.removeDefaultOutputListener(outputListener) }
            outputListener = nil
            await requestSystemRefresh(.deviceChanged)
        }
    }

    public func start(sources: Set<CaptureSourceID>) async throws -> AsyncStream<SourcedCaptureEvent> {
        // Claim the session first (synchronously), then drain whatever was running. Any start()
        // or stop() that runs while we are suspended bumps `generation` and wins.
        generation &+= 1
        let gen = generation
        startingCapture = true
        defer { if gen == generation { startingCapture = false } }
        micRebuildBudget = EngineRebuildBudget()
        await stopCurrent()
        let (stream, sink) = MeetingEventSink.make(capacity: eventBufferCapacity)
        guard gen == generation else {
            sink.finish()
            return stream
        }
        self.sink = sink
        meetingMicrophoneSelection = microphoneSelection
        micMuteGate = MeetingMuteGate()
        systemTapRefreshCount = 0
        // Every step re-checks `gen` after suspending: a stop() or newer start() that ran meanwhile
        // wins, and the producer built here is torn down instead of stored (Neon review 3, #1).
        if sources.contains(.microphone) {
            await startMicrophone(sink, generation: gen)
        }
        if sources.contains(.systemAudio), gen == generation {
            await startSystemAudio(sink, generation: gen)
        }
        if gen != generation { sink.finish() }
        return stream
    }

    public func stop() async {
        generation &+= 1
        startingCapture = false
        await stopCurrent()
    }

    // MARK: Microphone mute

    /// Mutes or unmutes the microphone track now. While muted, microphone samples are replaced by
    /// digital silence before any consumer; the system track keeps recording.
    public func setMicMuted(_ muted: Bool) {
        if micMuteGate.setMuted(muted, clock: clock) {
            LVLog.capture.info("meeting microphone muted=\(muted, privacy: .public)")
        }
    }

    /// Mutes or unmutes at an explicit host time (e.g. the key-down timestamp). Only samples not
    /// yet emitted are affected.
    public func setMicMuted(_ muted: Bool, at time: HostTime) {
        if micMuteGate.setMuted(muted, at: time) {
            LVLog.capture.info("meeting microphone muted=\(muted, privacy: .public)")
        }
    }

    public var isMicMuted: Bool { micMuteGate.isMuted }

    /// Capture events dropped for `source` in the current meeting because the consumer fell
    /// behind (each run of drops is reported on the stream as an `.overflow` gap).
    public func droppedEventCount(for source: CaptureSourceID) -> Int {
        sink?.droppedCount(for: source) ?? 0
    }

    /// Mute ranges of the current meeting (an open mute is closed at now). Metadata only.
    public func micMuteRanges() -> [MuteRange] {
        micMuteGate.ranges(closingAt: clock.now())
    }

    // MARK: System audio scope / refresh

    /// Application scope can be selected only while idle. Other scopes support live rebuilds.
    @discardableResult
    public func setSystemAudioScope(_ scope: SystemAudioScope) async -> Bool {
        guard scope != systemAudioScope else { return true }
        // Pin application scope for the entire session, including tap setup and recovery.
        if scope.isApplicationScoped || systemAudioScope.isApplicationScoped {
            guard sink == nil, !startingCapture else { return false }
        }
        systemAudioScope = scope
        if systemTap != nil { await requestSystemRefresh(.inPlace) }
        return true
    }

    /// Rebuilds the system tap in place (make-before-break) without dropping audio.
    public func refreshSystemAudio() async {
        guard systemTap != nil else { return }
        await requestSystemRefresh(.inPlace)
    }

    /// Tears down the current session. All shared state is detached synchronously before the
    /// first suspension, so a concurrent start() can never have its new producers or stream
    /// cleared by an older teardown that resumes later (Neon review 4, #1).
    private func stopCurrent() async {
        micHost?.stop()
        micHost = nil
        pendingSystemRefresh = nil
        attachingTapID = nil
        attachingRateChanged = false
        if let outputListener { SystemAudioTap.removeDefaultOutputListener(outputListener) }
        outputListener = nil
        systemTap?.stop()
        systemTap = nil
        let oldMic = micPipeline
        let oldSystem = systemPipeline
        let oldSink = sink
        micPipeline = nil
        systemPipeline = nil
        sink = nil
        // Producers are stopped; drain and flush what is left, then finish the old stream.
        if let oldMic { await oldMic.stop() }
        if let oldSystem { await oldSystem.stop() }
        oldSink?.finish()
    }

    // MARK: Microphone

    private func startMicrophone(_ sink: MeetingEventSink, generation gen: UInt64) async {
        do {
            try await MicrophoneEngineHost.ensureMicrophonePermission()
            guard gen == generation else { return }
            let host = MicrophoneEngineHost()
            let exclusion = dictationExclusion.newMeeting(at: clock.now())
            let ring = try host.start(device: MicrophoneDevices.current().resolve(meetingMicrophoneSelection).input)
            let pipeline = MeetingSourcePipeline(source: .microphone, sink: sink, clock: clock, muteGate: micMuteGate,
                                                 exclusion: exclusion)
            await pipeline.attach(ring)
            guard gen == generation, micHost == nil else {
                host.stop()
                sink.finish()      // superseded: no buffered events after stop()
                await pipeline.stop()
                return
            }
            micHost = host
            micPipeline = pipeline
            observeMicConfiguration(host)
            LVLog.capture.info("meeting microphone started")
        } catch {
            guard gen == generation else { return }
            let captureError = (error as? CaptureError) ?? .engineStartFailed(status: -1)
            sink.yield(SourcedCaptureEvent(source: .microphone, event: .failed(captureError)))
            LVLog.capture.error("meeting microphone failed: \(String(describing: captureError), privacy: .public)")
        }
    }

    private func observeMicConfiguration(_ host: MicrophoneEngineHost) {
        host.observeChanges { [weak self] identity in
            guard let self else { return }
            Task { await self.restartMicrophone(hostID: identity) }
        }
    }

    private func restartMicrophone(hostID: UUID, forceRebuild: Bool = false) async {
        guard let pipeline = micPipeline, let micHost, micHost.id == hostID else { return }
        LVLog.capture.info("meeting microphone configuration changed; restarting")
        // Selecting a non-default input makes a fresh engine post a configuration change right
        // after it starts, so rebuilding on every change loops forever. When the device is
        // unchanged, re-tap the same engine at its new format instead.
        if !forceRebuild, let device = micHost.device, device == MicrophoneDevices.current().resolve(meetingMicrophoneSelection).input {
            do {
                guard let ring = try micHost.restartInPlace() else { return }
                pipeline.emit(.deviceChanged)
                await pipeline.attach(ring) // the assembler records the host-time gap
                return
            } catch {
                LVLog.capture.error("meeting microphone in-place restart failed code=\((error as NSError).code, privacy: .public)")
            }
        }
        guard micRebuildBudget.allow(at: clock.now()) else {
            LVLog.capture.error("meeting microphone kept changing configuration; stopped restarting it")
            micHost.stop()
            self.micHost = nil
            pipeline.emit(.failed(.engineStartFailed(status: -1)))
            return
        }
        micHost.stop()
        self.micHost = nil
        pipeline.emit(.deviceChanged)
        let gen = generation
        let outcome = await SystemRestartBackoff.microphone.run(
            shouldContinue: { gen == self.generation && self.micPipeline === pipeline && self.micHost == nil },
            attempt: {
                let host = MicrophoneEngineHost()
                let ring = try host.start(device: MicrophoneDevices.current().resolve(self.meetingMicrophoneSelection).input)
                await pipeline.attach(ring)
                guard gen == self.generation, self.micPipeline === pipeline, self.micHost == nil else {
                    host.stop()
                    return
                }
                self.micHost = host
                self.observeMicConfiguration(host)
            }
        )
        if case .failed(let error, _) = outcome {
            let captureError = (error as? CaptureError) ?? .engineStartFailed(status: -1)
            pipeline.emit(.failed(captureError))
        }
    }

    // MARK: System audio

    /// A tap for `scope` whose nominal-sample-rate listener restarts system audio when it fires
    /// for the tap that is still current.
    private func makeSystemTap(scope: SystemAudioScope) -> SystemAudioTap {
        SystemAudioTap(scope: scope, listenerQueue: halQueue) { [weak self] tapID in
            guard let self else { return }
            Task { await self.systemSampleRateChanged(tapID: tapID) }
        }
    }

    private func startSystemAudio(_ sink: MeetingEventSink, generation gen: UInt64) async {
        let scope = systemAudioScope
        let tap = makeSystemTap(scope: scope)
        do {
            let ring = try tap.start()
            let pipeline = MeetingSourcePipeline(
                source: .systemAudio, sink: sink, clock: clock,
                silencePolicy: silenceRefreshPolicy,
                onSustainedSilence: { [weak self] in
                    guard let self else { return }
                    Task { await self.sustainedSilenceDetected(generation: gen) }
                }
            )
            attachingTapID = tap.id
            await pipeline.attach(ring)
            guard gen == generation, systemTap == nil else {
                tap.stop()
                sink.finish()
                await pipeline.stop()
                return
            }
            systemPipeline = pipeline
            await adoptSystemTap(tap, scope: scope)
        } catch {
            tap.stop()
            guard gen == generation else { return }
            let captureError = (error as? CaptureError) ?? .tapCreationFailed(status: -1)
            sink.yield(SourcedCaptureEvent(source: .systemAudio, event: .failed(captureError)))
            LVLog.capture.error("system audio tap failed: \(String(describing: captureError), privacy: .public)")
        }
    }

    private func adoptSystemTap(_ tap: SystemAudioTap, scope: SystemAudioScope) async {
        systemTap = tap
        attachingTapID = nil
        updateOutputListener(for: scope)
        if attachingRateChanged {
            attachingRateChanged = false
            await requestSystemRefresh(.deviceChanged)
        } else if scope != systemAudioScope {
            await requestSystemRefresh(.inPlace)
        }
    }

    /// Installs (or removes) the default-output listener to match the scope.
    private func updateOutputListener(for scope: SystemAudioScope) {
        if scope.followsDefaultOutput {
            guard outputListener == nil else { return }
            outputListener = SystemAudioTap.addDefaultOutputListener(queue: halQueue) { [weak self] listenerID in
                guard let self else { return }
                Task { await self.defaultOutputChanged(listenerID: listenerID) }
            }
        } else if let outputListener {
            SystemAudioTap.removeDefaultOutputListener(outputListener)
            self.outputListener = nil
        }
    }
}

extension MeetingCaptureEngine {
    fileprivate func defaultOutputChanged(listenerID: UUID) async {
        guard outputListener?.id == listenerID else { return }
        await requestSystemRefresh(.deviceChanged)
    }

    /// The tapped device's nominal sample rate changed (e.g. Bluetooth A2DP -> HFP when a call
    /// opens the headset mic). The running IOProc stamps blocks with the old rate, so rebuild
    /// break-before-make; the assembler records the host-time gap. Ignored for a stale tap.
    fileprivate func systemSampleRateChanged(tapID: UUID) async {
        if attachingTapID == tapID {
            attachingRateChanged = true
            return
        }
        guard let current = systemTap, current.id == tapID else { return }
        LVLog.capture.info("system audio device sample rate changed; restarting tap")
        await requestSystemRefresh(.deviceChanged)
    }

    fileprivate func sustainedSilenceDetected(generation: UInt64) async {
        guard generation == self.generation, systemTap != nil else { return }
        LVLog.capture.info("system audio digitally silent; refreshing tap in place")
        await requestSystemRefresh(.inPlace)
    }

    /// Coalesces bursts of refresh requests (route changes, silence, scope changes): one rebuild
    /// at a time, re-run once if more requests arrived meanwhile. A pending device change wins
    /// over an in-place refresh.
    private func requestSystemRefresh(_ kind: SystemRefresh) async {
        let gen = generation
        if restartingGeneration == gen {
            pendingSystemRefresh = kind.merged(with: pendingSystemRefresh)
            return
        }
        restartingGeneration = gen
        defer { if restartingGeneration == gen { restartingGeneration = nil } }
        var next: SystemRefresh? = kind
        while gen == generation, let current = next {
            pendingSystemRefresh = nil
            switch current {
            case .deviceChanged: await restartSystemAudioOnce()
            case .inPlace: await refreshSystemAudioInPlaceOnce()
            }
            next = pendingSystemRefresh
        }
    }

    /// The default output device changed (e.g. headphones plugged in) or its sample rate did:
    /// rebuild the tap and its aggregate device on the new device. The assembler records the
    /// host-time gap. A rebuild that fails is retried with backoff (`SystemRestartBackoff`), since
    /// a Bluetooth route switch can leave the device mid-transition for a moment; only when every
    /// attempt fails does the system source emit a terminal `.failed`.
    private func restartSystemAudioOnce() async {
        guard let pipeline = systemPipeline, let old = systemTap else { return }
        LVLog.capture.info("system audio device changed; restarting system audio tap")
        old.stop()
        systemTap = nil
        pipeline.emit(.deviceChanged)
        let gen = generation
        let outcome = await SystemRestartBackoff.systemAudio.run(
            shouldContinue: { gen == self.generation && self.systemPipeline === pipeline },
            attempt: { () throws -> Bool in
                let scope = self.systemAudioScope
                let tap = self.makeSystemTap(scope: scope)
                let ring: StampedSampleRing
                do {
                    ring = try tap.start()
                } catch {
                    tap.stop()
                    throw error
                }
                self.attachingTapID = tap.id
                await pipeline.attach(ring)
                guard gen == self.generation, self.systemPipeline === pipeline else {
                    tap.stop() // the meeting stopped (or restarted) while we were attaching
                    return false
                }
                await self.adoptSystemTap(tap, scope: scope)
                return true
            }
        )
        switch outcome {
        case .succeeded(let installed, let attempts):
            if installed && attempts > 1 {
                LVLog.capture.info("system audio tap rebuilt after \(attempts, privacy: .public) attempts")
            }
        case .abandoned:
            break // stopped or superseded meanwhile
        case .failed(let error, let attempts):
            LVLog.capture.error("system audio tap rebuild failed after \(attempts, privacy: .public) attempts")
            pipeline.emit(.failed((error as? CaptureError) ?? .tapCreationFailed(status: -1)))
        }
    }

    /// Make-before-break rebuild: start the new tap, switch the pipeline to its ring (draining
    /// the old ring first), then stop the old tap. The old tap keeps running if the new one fails.
    private func refreshSystemAudioInPlaceOnce() async {
        guard let pipeline = systemPipeline, let old = systemTap else { return }
        let gen = generation
        let scope = systemAudioScope
        let tap = makeSystemTap(scope: scope)
        do {
            let ring = try tap.start()
            attachingTapID = tap.id
            await pipeline.attach(ring)
            guard gen == generation, systemPipeline === pipeline, systemTap === old else {
                tap.stop() // stopped, restarted or rebuilt by a device change meanwhile
                return
            }
            old.stop()
            systemTapRefreshCount += 1
            await adoptSystemTap(tap, scope: scope)
        } catch {
            tap.stop()
            LVLog.capture.error("system audio in-place refresh failed; keeping the current tap")
        }
    }
}

/// Consumer for one meeting source: drains its ring every 10 ms on a private queue, resamples,
/// and yields events into the bounded `MeetingEventSink`. Mutable state is confined to `queue`.
final class MeetingSourcePipeline: @unchecked Sendable {
    let source: CaptureSourceID
    private let queue: DispatchQueue
    private let sink: MeetingEventSink
    private let clock: any HostClock
    private let assembler = CanonicalStreamAssembler()
    private let muteGate: MeetingMuteGate?
    private let exclusion: MeetingMuteGate?
    private var silenceMonitor: DigitalSilenceMonitor?
    private let onSustainedSilence: (@Sendable () -> Void)?
    private var ring: StampedSampleRing?
    private var timer: (any DispatchSourceTimer)?
    private var stopped = false

    init(
        source: CaptureSourceID,
        sink: MeetingEventSink,
        clock: any HostClock,
        muteGate: MeetingMuteGate? = nil,
        exclusion: MeetingMuteGate? = nil,
        silencePolicy: DigitalSilenceMonitor.Policy = .disabled,
        onSustainedSilence: (@Sendable () -> Void)? = nil
    ) {
        self.source = source
        self.sink = sink
        self.clock = clock
        self.muteGate = muteGate
        self.exclusion = exclusion
        self.silenceMonitor = silencePolicy.enabled && onSustainedSilence != nil ? DigitalSilenceMonitor(policy: silencePolicy) : nil
        self.onSustainedSilence = onSustainedSilence
        self.queue = DispatchQueue(label: "app.localvoice.capture.meeting.\(source.rawValue)", qos: .userInitiated)
    }

    deinit {
        timer?.cancel()
    }

    func emit(_ event: CaptureEvent) {
        sink.yield(SourcedCaptureEvent(source: source, event: event))
    }

    /// Switches to a new producer ring (after draining the old one) and starts draining.
    /// A no-op after `stop()`, so a late restart can never revive a stopped pipeline's timer.
    func attach(_ newRing: StampedSampleRing) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                guard !self.stopped else {
                    done.resume()
                    return
                }
                self.drainOnQueue()
                self.ring = newRing
                if self.timer == nil {
                    let t = DispatchSource.makeTimerSource(queue: self.queue)
                    t.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10), leeway: .milliseconds(4))
                    t.setEventHandler { [weak self] in self?.drainOnQueue() }
                    t.resume()
                    self.timer = t
                }
                done.resume()
            }
        }
    }

    /// Final drain + converter flush; stops the timer. Call after the producer is stopped.
    func stop() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async {
                defer { done.resume() }
                guard !self.stopped else { return }
                self.drainOnQueue()
                do {
                    self.forward(try self.assembler.flush())
                } catch {
                    LVLog.capture.error("meeting resampler flush failed")
                }
                self.timer?.cancel()
                self.timer = nil
                self.ring = nil
                self.stopped = true
            }
        }
    }

    private func drainOnQueue() {
        guard let ring else { return }
        do {
            forward(try assembler.drain(ring, now: clock.now()))
        } catch {
            LVLog.capture.error("meeting resampler failed; resetting converter")
            assembler.reset()
            emit(.failed(.converterFailed))
        }
    }

    private func forward(_ events: [CanonicalStreamEvent]) {
        for event in events {
            switch event {
            case .samples(let samples, let start, _):
                let gated = muteGate?.apply(samples, start: start) ?? samples
                let output = exclusion?.apply(gated, start: start) ?? gated
                emit(.audio(PCMChunk(samples: output, start: start, intentionallySilent: exclusion?.isMuted == true)))
                if silenceMonitor?.observe(samples) == true {
                    onSustainedSilence?()
                }
            case .gap(let gap):
                emit(.gap(gap))
            }
        }
    }
}

/// Retry schedule for rebuilding a capture source after a device change: one immediate attempt,
/// then one retry after each delay (default 250 ms, 500 ms, 1 s).
struct SystemRestartBackoff: Sendable {
    static let microphone = SystemRestartBackoff(delays: [.milliseconds(100), .milliseconds(250), .milliseconds(500)])
    static let systemAudio = SystemRestartBackoff(delays: [.milliseconds(250), .milliseconds(500), .milliseconds(1000)])

    let delays: [Duration]

    enum Outcome<Value> {
        case succeeded(Value, attempts: Int)
        /// `shouldContinue` turned false (meeting stopped / superseded) or the task was cancelled.
        case abandoned(attempts: Int)
        /// Every attempt threw; carries the last error.
        case failed(any Error, attempts: Int)
    }

    var maxAttempts: Int { delays.count + 1 }

    /// Runs `attempt` until it returns without throwing, sleeping the next delay after each
    /// failure. `shouldContinue` is checked before every retry (after the sleep).
    func run<Value>(
        isolation: isolated (any Actor)? = #isolation,
        shouldContinue: () -> Bool = { true },
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        attempt: () async throws -> Value
    ) async -> Outcome<Value> {
        var lastError: any Error = CaptureError.tapCreationFailed(status: -1)
        for index in 0..<maxAttempts {
            if index > 0 {
                do {
                    try await sleep(delays[index - 1])
                } catch {
                    return .abandoned(attempts: index)
                }
                guard shouldContinue(), !Task.isCancelled else { return .abandoned(attempts: index) }
            }
            do {
                return .succeeded(try await attempt(), attempts: index + 1)
            } catch {
                lastError = error
                LVLog.capture.warning("capture source rebuild attempt \(index + 1, privacy: .public) of \(maxAttempts, privacy: .public) failed")
            }
        }
        return .failed(lastError, attempts: maxAttempts)
    }
}

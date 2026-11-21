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
/// (e.g. mic-only when the tap cannot be created). Meetings have no mute in this build.
public actor MeetingCaptureEngine: MeetingCapturing {
    private let clock: any HostClock
    private var continuation: AsyncStream<SourcedCaptureEvent>.Continuation?
    private var micHost: MicrophoneEngineHost?
    private var micPipeline: MeetingSourcePipeline?
    private var micObserver: (any NSObjectProtocol)?
    private var systemTap: SystemAudioTap?
    private var systemPipeline: MeetingSourcePipeline?
    private var outputListener: DefaultOutputListenerToken?
    /// Incremented by start() and stop(); a device-change restart that resumes after a newer
    /// start/stop discards the producer it built instead of storing it (Neon re-review #4).
    private var generation: UInt64 = 0
    private var systemRestartInFlight = false
    private var systemRestartPending = false
    private let halQueue = DispatchQueue(label: "app.localvoice.capture.hal")

    public init() {
        self.clock = SystemHostClock()
    }

    public init(clock: any HostClock) {
        self.clock = clock
    }

    public func start(sources: Set<CaptureSourceID>) async throws -> AsyncStream<SourcedCaptureEvent> {
        // Claim the session first (synchronously), then drain whatever was running. Any start()
        // or stop() that runs while we are suspended bumps `generation` and wins.
        generation &+= 1
        let gen = generation
        await stopCurrent()
        let (stream, continuation) = AsyncStream<SourcedCaptureEvent>.makeStream(bufferingPolicy: .unbounded)
        guard gen == generation else {
            continuation.finish()
            return stream
        }
        self.continuation = continuation
        // Every step re-checks `gen` after suspending: a stop() or newer start() that ran meanwhile
        // wins, and the producer built here is torn down instead of stored (Neon review 3, #1).
        if sources.contains(.microphone) {
            await startMicrophone(continuation, generation: gen)
        }
        if sources.contains(.systemAudio), gen == generation {
            await startSystemAudio(continuation, generation: gen)
        }
        if gen != generation { continuation.finish() }
        return stream
    }

    public func stop() async {
        generation &+= 1
        await stopCurrent()
    }

    /// Tears down the current session. All shared state is detached synchronously before the
    /// first suspension, so a concurrent start() can never have its new producers or stream
    /// cleared by an older teardown that resumes later (Neon review 4, #1).
    private func stopCurrent() async {
        if let micObserver { NotificationCenter.default.removeObserver(micObserver) }
        micObserver = nil
        micHost?.stop()
        micHost = nil
        systemRestartPending = false
        if let outputListener { SystemAudioTap.removeDefaultOutputListener(outputListener) }
        outputListener = nil
        systemTap?.stop()
        systemTap = nil
        let oldMic = micPipeline
        let oldSystem = systemPipeline
        let oldContinuation = continuation
        micPipeline = nil
        systemPipeline = nil
        continuation = nil
        // Producers are stopped; drain and flush what is left, then finish the old stream.
        if let oldMic { await oldMic.stop() }
        if let oldSystem { await oldSystem.stop() }
        oldContinuation?.finish()
    }

    // MARK: Microphone

    private func startMicrophone(_ continuation: AsyncStream<SourcedCaptureEvent>.Continuation, generation gen: UInt64) async {
        do {
            try await MicrophoneEngineHost.ensureMicrophonePermission()
            guard gen == generation else { return }
            let host = MicrophoneEngineHost()
            let ring = try host.start()
            let pipeline = MeetingSourcePipeline(source: .microphone, continuation: continuation, clock: clock)
            await pipeline.attach(ring)
            guard gen == generation, micHost == nil else {
                host.stop()
                continuation.finish()      // superseded: no buffered events after stop()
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
            continuation.yield(SourcedCaptureEvent(source: .microphone, event: .failed(captureError)))
            LVLog.capture.error("meeting microphone failed: \(String(describing: captureError), privacy: .public)")
        }
    }

    private func observeMicConfiguration(_ host: MicrophoneEngineHost) {
        micObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: host.engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.restartMicrophone() }
        }
    }

    private func restartMicrophone() async {
        guard let pipeline = micPipeline, micHost != nil else { return }
        LVLog.capture.info("meeting microphone configuration changed; restarting")
        if let micObserver { NotificationCenter.default.removeObserver(micObserver) }
        micObserver = nil
        micHost?.stop()
        micHost = nil
        pipeline.emit(.deviceChanged)
        let gen = generation
        do {
            let host = MicrophoneEngineHost()
            let ring = try host.start()
            await pipeline.attach(ring) // the assembler records the host-time gap
            guard gen == generation, micPipeline === pipeline, micHost == nil else {
                host.stop() // stop()/start() ran meanwhile, or another restart won: never leak a live engine
                return
            }
            micHost = host
            observeMicConfiguration(host)
        } catch {
            let captureError = (error as? CaptureError) ?? .engineStartFailed(status: -1)
            pipeline.emit(.failed(captureError))
        }
    }

    // MARK: System audio

    private func startSystemAudio(_ continuation: AsyncStream<SourcedCaptureEvent>.Continuation, generation gen: UInt64) async {
        let tap = SystemAudioTap()
        do {
            let ring = try tap.start()
            let pipeline = MeetingSourcePipeline(source: .systemAudio, continuation: continuation, clock: clock)
            await pipeline.attach(ring)
            guard gen == generation, systemTap == nil else {
                tap.stop()
                continuation.finish()
                await pipeline.stop()
                return
            }
            systemTap = tap
            systemPipeline = pipeline
            outputListener = SystemAudioTap.addDefaultOutputListener(queue: halQueue) { [weak self] in
                guard let self else { return }
                Task { await self.restartSystemAudio() }
            }
        } catch {
            tap.stop()
            guard gen == generation else { return }
            let captureError = (error as? CaptureError) ?? .tapCreationFailed(status: -1)
            continuation.yield(SourcedCaptureEvent(source: .systemAudio, event: .failed(captureError)))
            LVLog.capture.error("system audio tap failed: \(String(describing: captureError), privacy: .public)")
        }
    }
}

extension MeetingCaptureEngine {
    /// The default output device changed (e.g. headphones plugged in): rebuild the tap and its
    /// aggregate device on the new device. The assembler records the host-time gap.
    fileprivate func restartSystemAudio() async {
        // Coalesce bursts of route-change notifications: one restart at a time, re-run once if
        // more changes arrived meanwhile.
        if systemRestartInFlight { systemRestartPending = true; return }
        systemRestartInFlight = true
        defer { systemRestartInFlight = false }
        repeat {
            systemRestartPending = false
            await restartSystemAudioOnce()
        } while systemRestartPending
    }

    private func restartSystemAudioOnce() async {
        guard let pipeline = systemPipeline, let old = systemTap else { return }
        LVLog.capture.info("default output device changed; restarting system audio tap")
        old.stop()
        systemTap = nil
        pipeline.emit(.deviceChanged)
        let gen = generation
        let tap = SystemAudioTap()
        do {
            let ring = try tap.start()
            await pipeline.attach(ring)
            guard gen == generation, systemPipeline === pipeline else {
                tap.stop() // the meeting stopped (or restarted) while we were attaching
                return
            }
            systemTap = tap
        } catch {
            tap.stop()
            pipeline.emit(.failed((error as? CaptureError) ?? .tapCreationFailed(status: -1)))
        }
    }
}

/// Consumer for one meeting source: drains its ring every 10 ms on a private queue, resamples,
/// and yields events. Mutable state is confined to `queue`.
final class MeetingSourcePipeline: @unchecked Sendable {
    let source: CaptureSourceID
    private let queue: DispatchQueue
    private let continuation: AsyncStream<SourcedCaptureEvent>.Continuation
    private let clock: any HostClock
    private let assembler = CanonicalStreamAssembler()
    private var ring: StampedSampleRing?
    private var timer: (any DispatchSourceTimer)?

    init(source: CaptureSourceID, continuation: AsyncStream<SourcedCaptureEvent>.Continuation, clock: any HostClock) {
        self.source = source
        self.continuation = continuation
        self.clock = clock
        self.queue = DispatchQueue(label: "app.localvoice.capture.meeting.\(source.rawValue)", qos: .userInitiated)
    }

    deinit {
        timer?.cancel()
    }

    func emit(_ event: CaptureEvent) {
        continuation.yield(SourcedCaptureEvent(source: source, event: event))
    }

    /// Switches to a new producer ring (after draining the old one) and starts draining.
    func attach(_ newRing: StampedSampleRing) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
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
                self.drainOnQueue()
                do {
                    self.forward(try self.assembler.flush())
                } catch {
                    LVLog.capture.error("meeting resampler flush failed")
                }
                self.timer?.cancel()
                self.timer = nil
                self.ring = nil
                done.resume()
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
                emit(.audio(PCMChunk(samples: samples, start: start)))
            case .gap(let gap):
                emit(.gap(gap))
            }
        }
    }
}

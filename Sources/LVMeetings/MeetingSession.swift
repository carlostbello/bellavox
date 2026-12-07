import Foundation
import LVCore
import os
import Synchronization

public enum MeetingCaptureIssue: Sendable, Equatable {
    /// A source failed to start or stopped (e.g. system audio permission denied -> mic-only).
    case captureFailed(CaptureSourceID, CaptureError)
    /// Writing a track failed; that source stops being recorded.
    case writeFailed(CaptureSourceID)

    public var source: CaptureSourceID {
        switch self {
        case .captureFailed(let s, _), .writeFailed(let s): return s
        }
    }
}

public enum MeetingSessionState: Sendable, Equatable {
    case idle
    case recording(MeetingID, activeSources: [CaptureSourceID], issues: [MeetingCaptureIssue])
    case stopping(MeetingID)

    public var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }
}

/// Live level for one meeting source, for the recording UI. `silentSeconds` counts how long the
/// source has delivered only digital silence: a denied System Audio Recording permission can make
/// the process tap deliver zeros instead of failing (plan §8.1 #10), so the UI warns on it.
public struct MeetingSourceLevel: Sendable, Equatable {
    public let source: CaptureSourceID
    /// Peak absolute sample value of the latest chunk, 0...1.
    public let peak: Float
    public let silentSeconds: Double
    public init(source: CaptureSourceID, peak: Float, silentSeconds: Double) {
        self.source = source
        self.peak = peak
        self.silentSeconds = silentSeconds
    }
    /// Threshold for the "no system audio is reaching Local Voice" warning.
    public static let silenceWarningSeconds: Double = 20
    public var looksDigitallySilent: Bool { silentSeconds >= Self.silenceWarningSeconds }
}

public enum MeetingSessionError: Error, Sendable, Equatable {
    case alreadyRecording
    case notRecording
    /// `start` is still opening tracks / devices; stop after it returns.
    case startInProgress
    case noSources
}

public struct MeetingRecordingSummary: Sendable, Equatable {
    public let header: MeetingHeader
    public let tracks: [TrackSummary]
    public let issues: [MeetingCaptureIssue]
    /// The session stopped itself because every requested source failed (no audio source was
    /// left to record), rather than because someone called `stop()`.
    public let stoppedForSourceLoss: Bool

    public init(header: MeetingHeader, tracks: [TrackSummary], issues: [MeetingCaptureIssue], stoppedForSourceLoss: Bool = false) {
        self.header = header
        self.tracks = tracks
        self.issues = issues
        self.stoppedForSourceLoss = stoppedForSourceLoss
    }

    /// True when system audio was requested but not recorded (mic-only meeting).
    public var systemAudioUnavailable: Bool {
        !header.sources.contains(.systemAudio) && issues.contains { $0.source == .systemAudio }
    }

    /// Every source that had any issue, in canonical order: `.partial` when the track kept
    /// audio from before the failure, `.notRecorded` when the source was dropped entirely.
    public var sourceLosses: [MeetingSourceLoss] {
        let failed = Set(issues.map(\.source))
        return CaptureSourceID.allCases.filter(failed.contains).map { source in
            header.sources.contains(source) ? .partial(source) : .notRecorded(source)
        }
    }
}

public enum MeetingSourceLoss: Sendable, Equatable {
    /// The source failed mid-meeting; its track keeps what was captured before.
    case partial(CaptureSourceID)
    /// The source never produced audio and is not part of the meeting.
    case notRecorded(CaptureSourceID)
}

/// Explicit meeting recording: independent per-source tracks on one host-time timeline.
///
/// `start` creates the header, opens one `TrackWriting` per requested source, then consumes the
/// capture stream (chunks and gaps go to the matching writer; gaps are also recorded in the
/// header, which is persisted on each gap so a crash leaves a recoverable header; `.overflow`
/// gaps persist it at most once per 5 s so a slow disk is not hammered further). A source that
/// fails is recorded as an issue and the others continue; when *every* source has failed the
/// session stops itself (`MeetingRecordingSummary.stoppedForSourceLoss`, also kept in
/// `lastStopSummary`) instead of "recording" nothing. `stop` closes every writer and stores
/// the final header; a source that failed without producing audio is dropped from
/// `header.sources` (e.g. system audio denied -> mic-only meeting).
///
/// Stop drains everything the capture already queued (audio, overflow gaps, failures). The
/// drain watchdog is progress-based: it gives up only when no event completes for
/// `stopDrainTimeout`, so a slow-but-moving writer is never truncated. If it does give up while
/// an event is stuck in a writer, every still-active source gets a `.writeFailed` issue, so a
/// truncated tail is never silent.
public actor MeetingSession {
    private let store: any MeetingStoring
    private let capture: any MeetingCapturing
    private let clock: any HostClock
    private let stopDrainTimeout: Duration

    private var header: MeetingHeader?
    /// Exclusive advisory `active.lock` held while recording, so readers (CLI, MCP, launch
    /// recovery) can tell an active meeting from an interrupted one. Released on every start
    /// failure and at the end of stop, after the final header is stored.
    private var activeLock: (any MeetingLockHandle)?
    private var writers: [CaptureSourceID: any TrackWriting] = [:]
    private var issues: [MeetingCaptureIssue] = []
    private var failedSources: Set<CaptureSourceID> = []
    private var sourcesWithAudio: Set<CaptureSourceID> = []
    private let micPeak = Atomic<Float>(0)
    private let systemPeak = Atomic<Float>(0)
    private var lastSignal: [CaptureSourceID: HostTime] = [:]
    private var levelOrigin: HostTime?
    /// When a gap last persisted the header (throttles `.overflow` gap writes).
    private var lastHeaderPersist: HostTime?
    /// Whether the microphone is muted in the current recording (the timeline keeps running, so
    /// the tracks stay aligned; system audio is unaffected). Muted samples are zeroed by the
    /// capture when it conforms to `MeetingMicrophoneMuting` (sample-accurate, before any
    /// consumer), otherwise by this session as chunks arrive. Never both.
    public private(set) var microphoneMuted = false
    /// The capture's own mute capability, if any (resolved once at init).
    private let captureMuting: (any MeetingMicrophoneMuting)?
    private var consumer: Task<Void, Never>?
    /// Set synchronously before `start`'s first suspension so overlapping starts and a stop in the
    /// middle of a start are rejected instead of interleaving (Neon review 3, #1).
    private var starting = false
    /// In-flight stop. Concurrent `stop()` callers await the same teardown instead of racing it,
    /// and `start` is rejected until it completes (Neon review 4, #2).
    private var stopTask: Task<MeetingRecordingSummary, any Error>?
    /// Every source failed; a self-initiated stop is (or was) running for this recording.
    private var stoppingForSourceLoss = false
    /// The most recent stop's summary (manual or automatic), so a caller that learns about an
    /// automatic stop from `stateUpdates()` can still read its issues.
    public private(set) var lastStopSummary: MeetingRecordingSummary?
    /// Drain bookkeeping for the progress-based stop watchdog.
    private var lastDrainProgress = ContinuousClock.now
    private var eventsInFlight = 0
    /// Bumped per recording, so an event that a wedged writer releases after its recording was
    /// torn down (and maybe a new one started) cannot touch the new recording's state.
    private var recordingEpoch = 0
    public private(set) var state: MeetingSessionState = .idle
    private var observers: [UUID: AsyncStream<MeetingSessionState>.Continuation] = [:]

    public init(store: any MeetingStoring, capture: any MeetingCapturing, clock: any HostClock = SystemHostClock(), stopDrainTimeout: Duration = .seconds(3)) {
        self.store = store
        self.capture = capture
        self.captureMuting = capture as? any MeetingMicrophoneMuting
        self.clock = clock
        self.stopDrainTimeout = stopDrainTimeout
    }

    public var currentMeeting: MeetingID? { header?.id }

    public func stateUpdates() -> AsyncStream<MeetingSessionState> {
        let (stream, continuation) = AsyncStream<MeetingSessionState>.makeStream(bufferingPolicy: .bufferingNewest(16))
        let id = UUID()
        observers[id] = continuation
        continuation.yield(state)
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            Task { await self.removeObserver(id) }
        }
        return stream
    }

    @discardableResult
    public func start(title: String, sources: Set<CaptureSourceID> = Set(CaptureSourceID.allCases), calendar: MeetingCalendarContext? = nil) async throws -> MeetingID {
        guard header == nil, consumer == nil, !starting, stopTask == nil else { throw MeetingSessionError.alreadyRecording }
        starting = true
        defer { starting = false }
        let ordered = CaptureSourceID.allCases.filter { sources.contains($0) }
        guard !ordered.isEmpty else { throw MeetingSessionError.noSources }

        let origin = clock.now()
        let newHeader = MeetingHeader(title: title, origin: origin, sources: ordered, calendar: calendar)
        try await store.create(newHeader)
        activeLock = try? await store.acquireActiveLock(newHeader.id)

        var opened: [CaptureSourceID: any TrackWriting] = [:]
        do {
            for source in ordered {
                opened[source] = try await store.trackWriter(newHeader.id, source: source, origin: origin)
            }
        } catch {
            for writer in opened.values { _ = try? await writer.close() }
            var ended = newHeader
            ended.endedAt = Date()
            try? await store.updateHeader(ended)
            await releaseActiveLock()
            throw error
        }

        header = newHeader
        writers = opened
        issues = []
        failedSources = []
        sourcesWithAudio = []
        setMeterPeak(0, source: .microphone)
        setMeterPeak(0, source: .systemAudio)
        lastSignal = [:]
        levelOrigin = origin
        lastHeaderPersist = nil
        microphoneMuted = false
        stoppingForSourceLoss = false
        eventsInFlight = 0
        recordingEpoch &+= 1

        let stream: AsyncStream<SourcedCaptureEvent>
        do {
            stream = try await capture.start(sources: Set(ordered))
        } catch {
            for writer in opened.values { _ = try? await writer.close() }
            var ended = newHeader
            ended.endedAt = Date()
            try? await store.updateHeader(ended)
            header = nil
            writers = [:]
            await releaseActiveLock()
            LVLog.meetings.error("meeting capture start failed")
            throw error
        }

        let startEpoch = recordingEpoch
        consumer = Task {
            for await event in stream {
                if Task.isCancelled { break }
                await self.process(event, epoch: startEpoch)
            }
        }
        LVLog.meetings.info("meeting started sources=\(ordered.count, privacy: .public)")
        publishRecordingState()
        return newHeader.id
    }

    /// Stops only if the session is recording (or already stopping) exactly `id`; otherwise
    /// throws `notRecording` and leaves any other recording untouched. The check and the stop
    /// start run without a suspension in between (actor-isolated), so a deferred stop for an
    /// earlier recording can never stop a newer one.
    @discardableResult
    public func stop(expecting id: MeetingID) async throws -> MeetingRecordingSummary {
        guard header?.id == id else { throw MeetingSessionError.notRecording }
        return try await stop()
    }

    @discardableResult
    public func stop() async throws -> MeetingRecordingSummary {
        guard !starting else { throw MeetingSessionError.startInProgress }
        if let stopTask { return try await stopTask.value }
        guard header != nil else { throw MeetingSessionError.notRecording }
        let task = Task { try await self.performStop() }
        stopTask = task
        defer { stopTask = nil }
        return try await task.value
    }

    private func performStop() async throws -> MeetingRecordingSummary {
        guard let started = header else { throw MeetingSessionError.notRecording }
        setState(.stopping(started.id))

        await capture.stop()
        var stalledSources: Set<CaptureSourceID> = []
        if let consumer {
            // Drain everything already queued. Give up only when the drain stops making progress.
            let drained = await drain(consumer)
            if !drained {
                consumer.cancel()
                // Only an event stuck in a writer means queued audio is being discarded. An idle
                // consumer whose stream simply never finished loses nothing.
                if eventsInFlight > 0, let current = header {
                    for source in current.sources where !failedSources.contains(source) {
                        stalledSources.insert(source)
                        fail(source, issue: .writeFailed(source), publish: false)
                    }
                    LVLog.meetings.error("meeting stop drain stalled; tail discarded sources=\(stalledSources.count, privacy: .public)")
                    // Whatever the wedged writer eventually returns belongs to a finished recording.
                    recordingEpoch &+= 1
                } else {
                    LVLog.meetings.error("meeting capture stream did not finish after stop")
                }
            }
        }
        consumer = nil

        var finished = header ?? started
        var summaries: [TrackSummary] = []
        for source in finished.sources {
            guard let writer = writers[source] else { continue }
            // Bound every writer close (not only stalled ones) so a hung final disk sync never
            // wedges Stop or prevents saving the final header.
            if let closed = await Self.close(writer, within: stopDrainTimeout) {
                summaries.append(closed)
            } else if !stalledSources.contains(source) {
                issues.append(.writeFailed(source))
            }
        }
        finished.sources = finished.sources.filter { !failedSources.contains($0) || sourcesWithAudio.contains($0) }
        finished.endedAt = Date()

        let summary = MeetingRecordingSummary(header: finished, tracks: summaries, issues: issues, stoppedForSourceLoss: stoppingForSourceLoss)
        lastStopSummary = summary
        microphoneMuted = false
        stoppingForSourceLoss = false
        header = nil
        writers = [:]
        setMeterPeak(0, source: .microphone)
        setMeterPeak(0, source: .systemAudio)
        setState(.idle)
        LVLog.meetings.info("meeting stopped tracks=\(summaries.count, privacy: .public) issues=\(summary.issues.count, privacy: .public)")
        do {
            try await store.updateHeader(finished)
        } catch {
            await releaseActiveLock()
            throw error
        }
        await releaseActiveLock()
        return summary
    }

    /// Releases the recording's `active.lock`, if held. Taken out before awaiting so a release
    /// can never run twice.
    private func releaseActiveLock() async {
        let lock = activeLock
        activeLock = nil
        await lock?.release()
    }

    /// Waits for `consumer` to finish draining. Returns false when no event completed for
    /// `stopDrainTimeout` (each processed event resets the deadline). Never awaits the consumer
    /// past that point, so a writer that never returns cannot hang stop.
    private func drain(_ consumer: Task<Void, Never>) async -> Bool {
        lastDrainProgress = .now
        let gate = OneShotGate<Bool>()
        Task {
            await consumer.value
            gate.resolve(true)
        }
        let timeout = stopDrainTimeout
        let watchdog = Task { [weak self] in
            while let self {
                let deadline = await self.lastDrainProgress + timeout
                if ContinuousClock.now >= deadline {
                    gate.resolve(false)
                    return
                }
                do { try await Task.sleep(until: deadline) } catch { return }
            }
        }
        let drained = await gate.wait()
        watchdog.cancel()
        return drained
    }

    /// Closes a writer that may be stuck, giving up (nil) after `timeout`.
    private static func close(_ writer: any TrackWriting, within timeout: Duration) async -> TrackSummary? {
        let gate = OneShotGate<TrackSummary?>()
        Task { gate.resolve(try? await writer.close()) }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            gate.resolve(nil)
        }
        let result = await gate.wait()
        timer.cancel()
        return result
    }

    /// Stores live meeting intelligence (provisional notes, chapters) on the recording's header
    /// and persists it. A `nil` argument leaves that field unchanged.
    @discardableResult
    public func updateIntelligence(notes: MeetingNotes? = nil, chapters: [MeetingChapter]? = nil) async throws -> MeetingHeader {
        guard var current = header else { throw MeetingSessionError.notRecording }
        if let notes { current.notes = notes }
        if let chapters { current.chapters = chapters }
        header = current
        try await store.updateHeader(current)
        return current
    }

    /// Mutes or unmutes the microphone track of the current recording; the system-audio track
    /// keeps recording either way. Returns the resulting mute state: false when nothing is
    /// recording, when the meeting has no microphone source, or when a stop raced the change.
    ///
    /// A capture that conforms to `MeetingMicrophoneMuting` is awaited, so its sample-accurate
    /// gate has switched before this returns; otherwise the session zero-fills microphone chunks
    /// itself as they arrive. The two paths are exclusive, so audio is never muted twice.
    @discardableResult
    public func setMicrophoneMuted(_ muted: Bool) async -> Bool {
        guard let current = header, state.isRecording, current.sources.contains(.microphone) else {
            if header == nil { microphoneMuted = false }
            return false
        }
        if let captureMuting {
            await captureMuting.setMicMuted(muted)
            // A stop (or a new meeting) may have run while we were suspended.
            guard header?.id == current.id, state.isRecording else { return false }
        }
        // A deliberate mute is not "no audio": restart the silence clock on unmute so the level
        // warning does not fire for time spent muted.
        if microphoneMuted && !muted { lastSignal[.microphone] = clock.now() }
        microphoneMuted = muted
        if muted { setMeterPeak(0, source: .microphone) }
        LVLog.meetings.info("meeting mic muted=\(muted, privacy: .public)")
        return muted
    }

    // MARK: - Events

    /// One consumed event; completing it counts as drain progress for the stop watchdog.
    private func process(_ sourced: SourcedCaptureEvent, epoch: Int) async {
        guard !Task.isCancelled, epoch == recordingEpoch else { return }
        eventsInFlight += 1
        await handle(sourced, epoch: epoch)
        guard epoch == recordingEpoch else { return }
        eventsInFlight -= 1
        lastDrainProgress = .now
    }

    private func handle(_ sourced: SourcedCaptureEvent, epoch: Int) async {
        let source = sourced.source
        guard header != nil, let writer = writers[source], !failedSources.contains(source) else { return }
        switch sourced.event {
        case .audio(let incoming):
            let mutedMic = source == .microphone && microphoneMuted
            // Zero-fill only when the capture cannot mute itself (it already zeroed otherwise).
            let chunk = mutedMic && captureMuting == nil
                ? PCMChunk(samples: [Float](repeating: 0, count: incoming.samples.count), start: incoming.start)
                : incoming
            var peak: Float = 0
            for sample in chunk.samples { peak = max(peak, abs(sample)) }
            setMeterPeak(mutedMic ? 0 : min(peak, 1), source: source)
            // A muted mic is silent on purpose: never let it trip the "no audio" warning.
            if peak > Self.digitalSilenceFloor || mutedMic {
                lastSignal[source] = clock.now()
            }
            do {
                try await writer.append(chunk)
                guard epoch == recordingEpoch else { return }
                sourcesWithAudio.insert(source)
            } catch {
                guard epoch == recordingEpoch else { return }
                fail(source, issue: .writeFailed(source))
            }
        case .gap(let gap):
            setMeterPeak(0, source: source)
            if var current = header {
                current.gaps[source, default: []].append(gap)
                header = current
                // Overflow means the disk is already behind: persist those at most once per
                // `overflowHeaderInterval` (stop always writes the final header). Other gaps
                // (sleep, device change) are rare and persisted immediately.
                if gap.reason != .overflow || shouldPersistOverflowHeader() {
                    lastHeaderPersist = clock.now()
                    try? await store.updateHeader(current)
                    guard epoch == recordingEpoch else { return }
                }
            }
            do {
                try await writer.mark(gap)
            } catch {
                guard epoch == recordingEpoch else { return }
                fail(source, issue: .writeFailed(source))
            }
        case .remoteFloorHandoff(let time):
            guard source == .systemAudio, var current = header, time >= current.origin else { return }
            let sample = Int((time.seconds(since: current.origin) * CanonicalAudio.sampleRate).rounded())
            var handoffs = current.systemFloorHandoffs ?? []
            guard handoffs.last.map({ sample > $0 }) ?? true else { return }
            handoffs.append(sample)
            current.systemFloorHandoffs = handoffs
            header = current
            try? await store.updateHeader(current)
        case .deviceChanged:
            LVLog.meetings.info("meeting device changed source=\(source.rawValue, privacy: .public)")
        case .failed(let error):
            fail(source, issue: .captureFailed(source, error))
        }
    }

    /// Minimum spacing between header writes caused by `.overflow` gaps.
    static let overflowHeaderInterval: Double = 5

    private func shouldPersistOverflowHeader() -> Bool {
        guard let last = lastHeaderPersist else { return true }
        return clock.now().seconds(since: last) >= Self.overflowHeaderInterval
    }

    /// Whether the microphone was last set muted in this meeting.
    public var micMuted: Bool { microphoneMuted }

    /// Below this peak a chunk counts as digital silence (≈ -100 dBFS).
    static let digitalSilenceFloor: Float = 1e-5

    /// Lock-free read for a display-paced meter. The caller supplies an active source.
    public nonisolated func meterPeak(for source: CaptureSourceID) -> Float {
        switch source {
        case .microphone: micPeak.load(ordering: .relaxed)
        case .systemAudio: systemPeak.load(ordering: .relaxed)
        }
    }

    private func setMeterPeak(_ peak: Float, source: CaptureSourceID) {
        switch source {
        case .microphone: micPeak.store(peak, ordering: .relaxed)
        case .systemAudio: systemPeak.store(peak, ordering: .relaxed)
        }
    }

    /// Current per-source levels and digital-silence health while recording (empty when idle).
    public func sourceLevels() -> [MeetingSourceLevel] {
        guard let current = header, state.isRecording else { return [] }
        let now = clock.now()
        let origin = levelOrigin ?? current.origin
        return current.sources.filter { !failedSources.contains($0) }.map { source in
            if source == .microphone && microphoneMuted {
                return MeetingSourceLevel(source: source, peak: 0, silentSeconds: 0)
            }
            let since = lastSignal[source] ?? origin
            return MeetingSourceLevel(source: source, peak: meterPeak(for: source), silentSeconds: max(0, now.seconds(since: since)))
        }
    }

    private func fail(_ source: CaptureSourceID, issue: MeetingCaptureIssue, publish: Bool = true) {
        // A source is reported once: later events for it are ignored anyway.
        guard failedSources.insert(source).inserted else { return }
        setMeterPeak(0, source: source)
        issues.append(issue)
        LVLog.meetings.error("meeting source failed source=\(source.rawValue, privacy: .public)")
        guard publish else { return }
        publishRecordingState()
        stopIfNoSourcesRemain()
    }

    /// With zero active sources nothing is being recorded: stop (closing the writers, keeping
    /// any audio captured before the failures) instead of staying in `.recording`. Runs as a
    /// separate task because the failing event is still being handled by the consumer that
    /// `stop` drains.
    private func stopIfNoSourcesRemain() {
        guard let current = header, state.isRecording, stopTask == nil, !stoppingForSourceLoss,
              current.sources.allSatisfy(failedSources.contains) else { return }
        stoppingForSourceLoss = true
        LVLog.meetings.error("meeting has no audio sources left; stopping")
        Task {
            do {
                _ = try await self.stop()
            } catch {
                LVLog.meetings.error("automatic meeting stop failed")
            }
        }
    }

    private func publishRecordingState() {
        guard let current = header else { return }
        let active = current.sources.filter { !failedSources.contains($0) }
        setState(.recording(current.id, activeSources: active, issues: issues))
    }

    private func setState(_ newState: MeetingSessionState) {
        state = newState
        for continuation in observers.values { continuation.yield(newState) }
    }

    private func removeObserver(_ id: UUID) {
        observers[id] = nil
    }
}

/// Resolves once with the first value; later resolutions are ignored. Lets a caller wait for
/// whichever of several unstructured tasks finishes first without awaiting the others.
final class OneShotGate<Value: Sendable>: Sendable {
    private struct State {
        var value: Value?
        var waiters: [CheckedContinuation<Value, Never>] = []
    }
    private let state = Mutex(State())

    func resolve(_ value: Value) {
        let waiters = state.withLock { st -> [CheckedContinuation<Value, Never>] in
            guard st.value == nil else { return [] }
            st.value = value
            defer { st.waiters = [] }
            return st.waiters
        }
        for waiter in waiters { waiter.resume(returning: value) }
    }

    func wait() async -> Value {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { st -> Value? in
                if let value = st.value { return value }
                st.waiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

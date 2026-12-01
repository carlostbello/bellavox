import Foundation
import LVCore
import os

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
/// fails is recorded as an issue and the others continue. `stop` closes every writer and stores
/// the final header; a source that failed without producing audio is dropped from
/// `header.sources` (e.g. system audio denied -> mic-only meeting).
public actor MeetingSession {
    private let store: any MeetingStoring
    private let capture: any MeetingCapturing
    private let clock: any HostClock
    private let stopDrainTimeout: Duration

    private var header: MeetingHeader?
    private var writers: [CaptureSourceID: any TrackWriting] = [:]
    private var issues: [MeetingCaptureIssue] = []
    private var failedSources: Set<CaptureSourceID> = []
    private var sourcesWithAudio: Set<CaptureSourceID> = []
    private var peaks: [CaptureSourceID: Float] = [:]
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
            throw error
        }

        header = newHeader
        writers = opened
        issues = []
        failedSources = []
        sourcesWithAudio = []
        peaks = [:]
        lastSignal = [:]
        levelOrigin = origin
        lastHeaderPersist = nil
        microphoneMuted = false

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
            LVLog.meetings.error("meeting capture start failed")
            throw error
        }

        consumer = Task {
            for await event in stream {
                await self.handle(event)
            }
        }
        LVLog.meetings.info("meeting started sources=\(ordered.count, privacy: .public)")
        publishRecordingState()
        return newHeader.id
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
        if let consumer {
            // The capture stream should finish on stop; never hang if it does not.
            let timeout = stopDrainTimeout
            let watchdog = Task {
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                consumer.cancel()
            }
            await consumer.value
            watchdog.cancel()
        }
        consumer = nil

        var finished = header ?? started
        var summaries: [TrackSummary] = []
        for source in finished.sources {
            guard let writer = writers[source] else { continue }
            do {
                summaries.append(try await writer.close())
            } catch {
                issues.append(.writeFailed(source))
            }
        }
        finished.sources = finished.sources.filter { !failedSources.contains($0) || sourcesWithAudio.contains($0) }
        finished.endedAt = Date()

        let summary = MeetingRecordingSummary(header: finished, tracks: summaries, issues: issues)
        microphoneMuted = false
        header = nil
        writers = [:]
        setState(.idle)
        LVLog.meetings.info("meeting stopped tracks=\(summaries.count, privacy: .public) issues=\(summary.issues.count, privacy: .public)")
        try await store.updateHeader(finished)
        return summary
    }

    /// Stores live meeting intelligence (provisional notes, chapters) on the recording's header
    /// and persists it. A `nil` argument leaves that field unchanged.
    public func updateIntelligence(notes: MeetingNotes? = nil, chapters: [MeetingChapter]? = nil) async throws {
        guard var current = header else { throw MeetingSessionError.notRecording }
        if let notes { current.notes = notes }
        if let chapters { current.chapters = chapters }
        header = current
        try await store.updateHeader(current)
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
        LVLog.meetings.info("meeting mic muted=\(muted, privacy: .public)")
        return muted
    }

    // MARK: - Events

    private func handle(_ sourced: SourcedCaptureEvent) async {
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
            peaks[source] = min(peak, 1)
            // A muted mic is silent on purpose: never let it trip the "no audio" warning.
            if peak > Self.digitalSilenceFloor || mutedMic {
                lastSignal[source] = clock.now()
            }
            do {
                try await writer.append(chunk)
                sourcesWithAudio.insert(source)
            } catch {
                fail(source, issue: .writeFailed(source))
            }
        case .gap(let gap):
            if var current = header {
                current.gaps[source, default: []].append(gap)
                header = current
                // Overflow means the disk is already behind: persist those at most once per
                // `overflowHeaderInterval` (stop always writes the final header). Other gaps
                // (sleep, device change) are rare and persisted immediately.
                if gap.reason != .overflow || shouldPersistOverflowHeader() {
                    lastHeaderPersist = clock.now()
                    try? await store.updateHeader(current)
                }
            }
            do {
                try await writer.mark(gap)
            } catch {
                fail(source, issue: .writeFailed(source))
            }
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

    /// Current per-source levels while recording (empty when idle). Poll at UI rate.
    public func sourceLevels() -> [MeetingSourceLevel] {
        guard let current = header, state.isRecording else { return [] }
        let now = clock.now()
        let origin = levelOrigin ?? current.origin
        return current.sources.filter { !failedSources.contains($0) }.map { source in
            if source == .microphone && microphoneMuted {
                return MeetingSourceLevel(source: source, peak: 0, silentSeconds: 0)
            }
            let since = lastSignal[source] ?? origin
            return MeetingSourceLevel(source: source, peak: peaks[source] ?? 0, silentSeconds: max(0, now.seconds(since: since)))
        }
    }

    private func fail(_ source: CaptureSourceID, issue: MeetingCaptureIssue) {
        failedSources.insert(source)
        issues.append(issue)
        LVLog.meetings.error("meeting source failed source=\(source.rawValue, privacy: .public)")
        publishRecordingState()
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

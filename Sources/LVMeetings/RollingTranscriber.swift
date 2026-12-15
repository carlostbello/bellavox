import Foundation
import LVCore
import LVDSP
import LVText
import os

/// Live rolling transcription of a recording meeting into a durable local draft
/// (`RollingTranscript`), strictly decoupled from capture.
///
/// Tails bounded CAF reads, keeping one meeting chunk and scheduler job in flight per pass.
/// Commits sentences once their seam settles and saves an atomic snapshot. Model, queue and
/// storage failures never interrupt capture. Stop drains the closed tracks before marking coverage.
public actor RollingTranscriber {
    public struct Configuration: Sendable, Equatable {
        public var pollInterval: Duration
        public var maxBacklogSeconds: Double
        public var catchupWindowSeconds: Double
        public var systemStallSeconds: Double
        public var echoHistorySeconds: Double
        public var publishThrottleSeconds: Double
        public var echoSuppression: EchoSuppression
        public var provisionalTitleMinChars: Int
        public var provisionalTitleMinSeconds: Double
        /// Upper bound of the exponential back-off after a model or queue failure, in passes.
        public var maxBackoffPasses: Int
        /// Live chapter window (`MeetingChapterDetector.Configuration.windowSeconds`).
        public var chapterWindowSeconds: Double

        public init(
            pollInterval: Duration = .milliseconds(500),
            maxBacklogSeconds: Double = 120.0,
            catchupWindowSeconds: Double = 14.4,
            systemStallSeconds: Double = 5.0,
            echoHistorySeconds: Double = 180.0,
            publishThrottleSeconds: Double = 2.0,
            echoSuppression: EchoSuppression = EchoSuppression(),
            provisionalTitleMinChars: Int = 80,
            provisionalTitleMinSeconds: Double = 60.0,
            maxBackoffPasses: Int = 20,
            chapterWindowSeconds: Double = 180
        ) {
            self.pollInterval = pollInterval
            self.maxBacklogSeconds = maxBacklogSeconds
            self.catchupWindowSeconds = catchupWindowSeconds
            self.systemStallSeconds = systemStallSeconds
            self.echoHistorySeconds = echoHistorySeconds
            self.publishThrottleSeconds = publishThrottleSeconds
            self.echoSuppression = echoSuppression
            self.provisionalTitleMinChars = provisionalTitleMinChars
            self.provisionalTitleMinSeconds = provisionalTitleMinSeconds
            self.maxBackoffPasses = max(1, maxBackoffPasses)
            self.chapterWindowSeconds = chapterWindowSeconds
        }
    }

    /// Reported after every publish and whenever live chapters or provisional notes change.
    public struct Update: Sendable, Equatable {
        public let meetingID: MeetingID
        public let transcript: RollingTranscript
        /// Live chapters when they changed in this pass; nil otherwise.
        public let chapters: [MeetingChapter]?
        /// Provisional notes when they were produced in this pass; nil otherwise.
        public let provisionalNotes: MeetingNotes?

        public init(meetingID: MeetingID, transcript: RollingTranscript, chapters: [MeetingChapter]? = nil, provisionalNotes: MeetingNotes? = nil) {
            self.meetingID = meetingID
            self.transcript = transcript
            self.chapters = chapters
            self.provisionalNotes = provisionalNotes
        }
    }

    /// Content-free status messages (safe for UI, CLI and MCP).
    public enum Message {
        public static let modelUnavailable = "Live transcription paused: speech model unavailable."
        public static let catchingUp = "Live transcription catching up."
        public static let audioUnavailable = "Live transcription paused: meeting audio unreadable."
    }

    private struct TrackState {
        var chunker: MeetingChunker
        var transcript: MeetingTrackTranscript
        var chunks: [MeetingChunk] = []
        var cursor = 0
        var available = 0
        var unavailable = false
        var incomplete = false
        var sealed = false

        init(source: CaptureSourceID) {
            chunker = MeetingChunker(source: source)
            transcript = MeetingTrackTranscript(source: source)
        }

        var complete: Bool { sealed && chunks.isEmpty && !incomplete && !unavailable }
        /// Sliding echo energy history: frame index of `decibels[0]` and the 20 ms levels.
        var energyBase = 0
        var decibels: [Float] = []
        var covered: Double = 0
    }

    private enum StepOutcome {
        case idle
        case advanced(more: Bool)
        case failed(message: String?, backoff: Bool)
    }

    private let store: any MeetingStoring
    private let scheduler: any InferenceScheduling
    private let asrModel: ModelDescriptor?
    private let notesGenerator: (@Sendable ([MeetingTranscriptLine]) async -> MeetingNotes?)?
    private let chapterJudge: (any MeetingTopicJudging)?
    public nonisolated let configuration: Configuration
    private let onUpdate: (@Sendable (Update) -> Void)?
    private static let sampleRate = CanonicalAudio.sampleRate

    // Session state
    private var meetingID: MeetingID?
    private var origin = HostTime(nanos: 0)
    private var sources: [CaptureSourceID] = []
    private var epoch = 0
    private var loop: Task<Void, Never>?
    private var passEpochInFlight: Int?
    private var passFinished: CheckedContinuation<Void, Never>?
    private var finishTask: Task<RollingTranscript?, Never>?
    private var inFlightJob: JobID?
    private var tracks: [CaptureSourceID: TrackState] = [:]
    private var published: [TranscriptSegment] = []
    private var pendingMic: [TranscriptSegment] = []
    /// Unfiltered mic sentences whose visible decisions can still change.
    private var echoTail: [TranscriptSegment] = []
    private var visibleEchoTail: Set<String> = []
    private var echoEvidenceProgress: (micEnd: Double, systemEnd: Double, systemSettled: Double)?
    private static let echoRevisitSeconds = 30.0
    private var sessionID = UUID()
    private var revision = 0
    private var errorMessage: String?
    private var publishedErrorMessage: String?
    private var publishedIncomplete = false
    private var segmentsDirty = false
    private var pendingRewriteFrom: Double?
    private var lastRewriteRevision = 0
    private var lastRewriteFromSeconds: Double?
    /// Published rewrites (bounded; see `RollingTranscript.rewriteHistory`).
    private var rewriteHistory: [RollingRewrite] = []
    private var rewriteHistoryBase = 0
    static let rewriteHistoryLimit = 256
    private var coveredOverall: Double = 0
    private var publishedCoverage: [CaptureSourceID: Double] = [:]
    private var lastPublishAt: ContinuousClock.Instant?
    private var hasPublishedSegments = false
    /// Highest segment `end` already persisted in a prior revision, so late-arriving cross-track
    /// segments ending at or before it trigger a cursor rewrite reset instead of being missed.
    private var publishedMaxEnd: Double = -.infinity
    private var backoffRemaining = 0
    private var backoffLevel = 0
    private var chapterTracker: LiveChapterTracker?
    private var chapters: [MeetingChapter] = []
    private var chapterLines: [MeetingTranscriptLine] = []
    private var settledCharacters = 0
    private var notesRequested = false
    private var bleedDropped = 0

    /// The most recently persisted snapshot (nil before the first publish).
    public private(set) var latestTranscript: RollingTranscript?

    public init(
        store: any MeetingStoring,
        scheduler: any InferenceScheduling,
        asrModel: ModelDescriptor? = nil,
        notesGenerator: (@Sendable ([MeetingTranscriptLine]) async -> MeetingNotes?)? = nil,
        chapterJudge: (any MeetingTopicJudging)? = nil,
        configuration: Configuration = Configuration(),
        onUpdate: (@Sendable (Update) -> Void)? = nil
    ) {
        self.store = store
        self.scheduler = scheduler
        self.asrModel = asrModel
        self.notesGenerator = notesGenerator
        self.chapterJudge = chapterJudge
        self.configuration = configuration
        self.onUpdate = onUpdate
    }

    // MARK: - Lifecycle

    /// Starts following `meetingID` and runs the polling loop until `stop()`.
    public func start(meetingID: MeetingID, origin: HostTime, sources: [CaptureSourceID]) async {
        await prepare(meetingID: meetingID, origin: origin, sources: sources)
        let runEpoch = epoch
        let interval = configuration.pollInterval
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let more = await self?.runPass(expectedEpoch: runEpoch) else { return }
                if Task.isCancelled { return }
                if !more { try? await Task.sleep(for: interval) }
            }
        }
    }

    /// Resets state for `meetingID` without starting the polling loop; drive it with
    /// `processOnce()` (deterministic tests, fixture-driven runs). `start` calls this first.
    public func prepare(meetingID: MeetingID, origin: HostTime, sources: [CaptureSourceID]) async {
        if let finishTask { _ = await finishTask.value }
        await cancelCurrent()
        self.meetingID = meetingID
        self.origin = origin
        let requested = Set(sources)
        self.sources = CaptureSourceID.allCases.filter(requested.contains)
        tracks = Dictionary(uniqueKeysWithValues: self.sources.map { ($0, TrackState(source: $0)) })
        published = []
        pendingMic = []
        echoTail = []
        visibleEchoTail = []
        echoEvidenceProgress = nil
        sessionID = UUID()
        revision = 0
        errorMessage = nil
        publishedErrorMessage = nil
        publishedIncomplete = false
        segmentsDirty = false
        pendingRewriteFrom = nil
        lastRewriteRevision = 0
        lastRewriteFromSeconds = nil
        rewriteHistory = []
        rewriteHistoryBase = 0
        coveredOverall = 0
        publishedCoverage = [:]
        lastPublishAt = nil
        hasPublishedSegments = false
        publishedMaxEnd = -.infinity
        backoffRemaining = 0
        backoffLevel = 0
        let chapterConfiguration = MeetingChapterDetector.Configuration(windowSeconds: configuration.chapterWindowSeconds)
        chapterTracker = chapterJudge.map { LiveChapterTracker(judge: $0, configuration: chapterConfiguration) }
        chapters = []
        chapterLines = []
        settledCharacters = 0
        notesRequested = false
        bleedDropped = 0
        latestTranscript = nil
        LVLog.meetings.info("rolling transcription prepared sources=\(self.sources.count, privacy: .public)")
    }

    /// One bounded processing pass: at most one chunk per active source (system audio first,
    /// so microphone sentences find their echo reference), then echo reconciliation, publish and
    /// live intelligence. A no-op while another pass is running or when not prepared.
    public func processOnce() async {
        _ = await runPass(expectedEpoch: epoch)
    }

    /// Stops polling, waits for the in-flight pass, then drains the closed tracks and publishes
    /// the remaining words. Call after the capture session has flushed its writers.
    /// Hex src/meeting/transcript/rolling.rs.
    @discardableResult
    public func stop() async -> RollingTranscript? {
        if let finishTask { return await finishTask.value }
        guard meetingID != nil else { return latestTranscript }
        let task = Task { await self.finish() }
        finishTask = task
        return await task.value
    }

    private func finish() async -> RollingTranscript? {
        let passEpoch = epoch
        defer { finishTask = nil }
        if passEpochInFlight == passEpoch {
            await withCheckedContinuation { passFinished = $0 }
        }
        guard passEpoch == epoch, let id = meetingID else { return latestTranscript }
        loop?.cancel()
        loop = nil

        var queueRetries = 0
        while passEpoch == epoch {
            if await runPass(expectedEpoch: passEpoch, draining: true) {
                queueRetries = 0
            } else if errorMessage == Message.catchingUp, queueRetries < 3 {
                queueRetries += 1
                try? await Task.sleep(for: .milliseconds(250))
            } else {
                break
            }
        }
        guard passEpoch == epoch else { return latestTranscript }
        for source in sources {
            guard var track = tracks[source] else { continue }
            if !track.sealed || !track.chunks.isEmpty || track.unavailable { track.incomplete = true }
            enqueue(track.transcript.finish(), source: source)
            tracks[source] = track
        }
        reconcileEcho(finishing: true)
        if await publishIfNeeded(id: id, epoch: passEpoch, caughtUp: true, force: true), let latestTranscript {
            onUpdate?(Update(meetingID: id, transcript: latestTranscript))
        }
        if passEpoch == epoch {
            meetingID = nil
            epoch &+= 1
        }
        LVLog.meetings.info("rolling transcription stopped revision=\(self.revision, privacy: .public)")
        return latestTranscript
    }

    private func cancelCurrent() async {
        epoch &+= 1
        loop?.cancel()
        loop = nil
        let job = inFlightJob
        inFlightJob = nil
        if let job { await scheduler.cancel(job) }
    }

    private var echoEnabled: Bool {
        configuration.echoSuppression.enabled && sources.contains(.microphone) && sources.contains(.systemAudio)
    }

    // MARK: - Pass

    /// Returns true when more audio is already waiting (the loop then skips its sleep).
    private func runPass(expectedEpoch: Int, draining: Bool = false) async -> Bool {
        guard expectedEpoch == epoch, let id = meetingID, passEpochInFlight != epoch,
              draining || finishTask == nil else { return false }
        let passEpoch = epoch
        passEpochInFlight = passEpoch
        defer {
            if passEpochInFlight == passEpoch {
                passEpochInFlight = nil
                passFinished?.resume()
                passFinished = nil
            }
        }

        if backoffRemaining > 0 && !draining {
            backoffRemaining -= 1
            return false
        }

        var more = false
        var anySuccess = false
        var failure: (message: String?, backoff: Bool)?
        let order: [CaptureSourceID] = sources.contains(.systemAudio)
            ? [.systemAudio] + sources.filter { $0 != .systemAudio }
            : sources
        for source in order {
            let outcome = await step(source, id: id, epoch: passEpoch, draining: draining)
            guard passEpoch == epoch else { return false }
            switch outcome {
            case .idle:
                break
            case .advanced(let waiting):
                anySuccess = true
                more = more || waiting
            case .failed(let message, let backoff):
                if failure == nil || message != nil { failure = (message, backoff || (failure?.backoff ?? false)) }
            }
        }

        if let failure {
            if let message = failure.message { errorMessage = message }
            if failure.backoff {
                backoffLevel = min(backoffLevel + 1, 16)
                backoffRemaining = min(1 << (backoffLevel - 1), configuration.maxBackoffPasses)
                if !draining { more = false }
            }
        } else if anySuccess {
            errorMessage = nil
            backoffLevel = 0
        }

        reconcileEcho()
        if draining { return more }
        let didPublish = await publishIfNeeded(id: id, epoch: passEpoch, caughtUp: !more)
        guard passEpoch == epoch else { return false }
        if didPublish, let latestTranscript {
            onUpdate?(Update(meetingID: id, transcript: latestTranscript))
        }
        if finishTask == nil { await runIntelligence(id: id, epoch: passEpoch) }
        return more
    }

    // MARK: - One track

    private func step(_ source: CaptureSourceID, id: MeetingID, epoch passEpoch: Int, draining: Bool) async -> StepOutcome {
        guard var track = tracks[source] else { return .idle }
        do {
            track.available = Int(clamping: try await store.trackFrameCount(id, source: source))
        } catch StorageError.notFound {
            track.available = 0
        } catch {
            if passEpoch == epoch { tracks[source]?.unavailable = true }
            return .failed(message: Message.audioUnavailable, backoff: false)
        }
        guard passEpoch == epoch else { return .idle }
        track.unavailable = false

        if !draining, Double(track.available - track.cursor) > configuration.maxBacklogSeconds * Self.sampleRate {
            let target = Self.align(track.available - Int(configuration.catchupWindowSeconds * Self.sampleRate), MeetingChunker.frame)
            if target > track.chunker.fedThrough {
                enqueue(track.transcript.finish(), source: source)
                track.chunks = []
                track.chunker = MeetingChunker(source: source, origin: target)
                track.cursor = target
                track.incomplete = true
                LVLog.meetings.info("rolling backlog shed source=\(source.rawValue, privacy: .public)")
            }
        }

        if let header = try? await store.meetingHeader(id) {
            track.transcript.gaps = SegmentBuilder.gaps(header, source: source)
        }
        guard passEpoch == epoch else { return .idle }
        if track.chunks.isEmpty { track.chunks = track.chunker.push([]) }
        let readableEnd = draining ? track.available : Self.align(track.available, MeetingChunker.frame)
        while track.chunks.isEmpty, track.chunker.fedThrough < readableEnd, !track.sealed {
            let start = track.chunker.fedThrough
            let end = min(readableEnd, start + MeetingChunker.readBlock)
            let samples: [Float]
            do {
                samples = try await store.readTrack(id, source: source, frames: start..<end)
            } catch {
                guard passEpoch == epoch else { return .idle }
                track.unavailable = true
                tracks[source] = track
                return .failed(message: Message.audioUnavailable, backoff: false)
            }
            guard passEpoch == epoch else { return .idle }
            guard samples.count == end - start else {
                track.unavailable = true
                tracks[source] = track
                return .failed(message: Message.audioUnavailable, backoff: false)
            }
            if echoEnabled { appendEnergies(&track, region: samples[...], startSample: start) }
            track.chunks = track.chunker.push(samples)
        }

        if draining, track.chunks.isEmpty, !track.sealed {
            track.sealed = track.chunker.fedThrough == track.available
            if track.sealed {
                if let final = track.chunker.finish() {
                    track.chunks.append(final)
                } else {
                    // Hex deliberately ignores a tail shorter than 300 ms.
                    track.cursor = track.available
                }
            }
        }
        tracks[source] = track
        guard let chunk = track.chunks.first else { return .idle }
        let waiting = track.chunks.count > 1 || (!track.sealed && track.chunker.fedThrough < readableEnd)
            || (draining && !track.sealed)

        let result: ASRResult
        let reduce = source == .microphone && echoEnabled && configuration.echoSuppression.parameters.reduceReference
        let samples = reduce ? await ReferenceReduction.input(chunk, id: id, store: store) : chunk.samples
        guard passEpoch == epoch else { return .idle }
        if MeetingChunkLevel.isSilent(samples[...]) {
            result = .silence
        } else {
            let job = JobID()
            inFlightJob = job
            defer { if inFlightJob == job { inFlightJob = nil } }
            do {
                result = try await scheduler.transcribe(
                    AudioSpan(samples: samples, start: origin.adding(seconds: Double(chunk.start) / Self.sampleRate)),
                    job: job, priority: .meeting, options: ASROptions(silenceRMSThreshold: 0)
                )
            } catch {
                guard passEpoch == epoch else { return .idle }
                switch error {
                case is CancellationError, InferenceError.cancelled:
                    return .failed(message: nil, backoff: false)
                case is ModelError, InferenceError.schedulerShutDown:
                    return .failed(message: Message.modelUnavailable, backoff: true)
                case InferenceError.queueFull:
                    return .failed(message: Message.catchingUp, backoff: true)
                default:
                    LVLog.meetings.error("rolling ASR chunk failed; skipped")
                    track.incomplete = true
                    enqueue(track.transcript.finish(), source: source)
                    result = .silence
                }
            }
        }
        guard passEpoch == epoch else { return .idle }

        track.chunks.removeFirst()
        track.cursor = chunk.end
        enqueue(track.transcript.accept(QuietPieceTranscript.filter(result, unheard: chunk.unheard), chunk: chunk), source: source)
        tracks[source] = track
        return .advanced(more: waiting)
    }

    private func enqueue(_ segments: [TranscriptSegment], source: CaptureSourceID) {
        if source == .microphone && echoEnabled {
            pendingMic += segments
        } else {
            segments.forEach { commit($0) }
        }
    }

    private func commit(_ segment: TranscriptSegment, settled: Bool = true) {
        if hasPublishedSegments, (segment.end * 1000).rounded() <= (publishedMaxEnd * 1000).rounded() {
            recordRewrite(from: segment.start)
        }
        published.append(segment)
        segmentsDirty = true
        if settled { settleForIntelligence(segment) }
    }

    private func settleForIntelligence(_ segment: TranscriptSegment) {
        settledCharacters += segment.text.count
        if chapterTracker != nil { chapterLines.append(MeetingTranscriptLine(segment)) }
    }

    private func recordRewrite(from start: Double) {
        // Cursor end positions are millisecond-quantized. Round the invalidation
        // boundary down so a reader at a rounded-down endpoint still resets.
        let boundary = (start * 1000).rounded(.down) / 1000
        pendingRewriteFrom = min(pendingRewriteFrom ?? boundary, boundary)
    }

    // MARK: - Echo

    private var echoHistoryFrames: Int {
        max(1, Int(configuration.echoHistorySeconds / configuration.echoSuppression.parameters.frameSeconds))
    }

    private func appendEnergies(_ track: inout TrackState, region: ArraySlice<Float>, startSample: Int) {
        let parameters = configuration.echoSuppression.parameters
        let frameSamples = max(1, Int((parameters.frameSeconds * Self.sampleRate).rounded()))
        let energies = EchoFrameEnergies.compute(samples: Array(region), sampleRate: Self.sampleRate, parameters: parameters)
        let startFrame = startSample / frameSamples
        placeEnergies(&track, startFrame: startFrame, decibels: energies.decibels, floor: parameters.floorDB)
    }

    /// Writes `decibels` at `startFrame` into the sliding history and trims it to the cap.
    private func placeEnergies(_ track: inout TrackState, startFrame: Int, decibels: [Float], floor: Float) {
        if track.decibels.isEmpty { track.energyBase = startFrame }
        let end = track.energyBase + track.decibels.count
        if startFrame > end {
            let gap = startFrame - end
            if gap >= echoHistoryFrames {
                track.decibels = []
                track.energyBase = startFrame
            } else {
                track.decibels += [Float](repeating: floor, count: gap)
            }
        } else if startFrame < end {
            let keep = max(0, startFrame - track.energyBase)
            track.decibels.removeSubrange(keep...)
            if startFrame < track.energyBase { track.energyBase = startFrame }
        }
        track.decibels += decibels
        let overflow = track.decibels.count - echoHistoryFrames
        if overflow > 0 {
            track.decibels.removeFirst(overflow)
            track.energyBase += overflow
        }
    }

    private func energyEndSeconds(_ track: TrackState) -> Double {
        Double(track.energyBase + track.decibels.count) * configuration.echoSuppression.parameters.frameSeconds
    }

    /// Hex src/meeting/transcript/rolling.rs. Capture progress, rather than age of an individual
    /// sentence, decides whether to wait for the system track.
    private func reconcileEcho(finishing: Bool = false) {
        guard echoEnabled, let mic = tracks[.microphone], let system = tracks[.systemAudio] else {
            pendingMic.forEach { commit($0) }
            pendingMic = []
            return
        }
        let systemAdvancing = !finishing && !system.unavailable
            && Double(mic.available - system.available) <= configuration.systemStallSeconds * Self.sampleRate
        let systemCursor = Double(system.cursor) / Self.sampleRate
        let systemSettled = min(systemCursor, system.transcript.pending.first?.start ?? systemCursor)
        let systemCovered = energyEndSeconds(system)
        if configuration.echoSuppression.parameters.reconcileTranscriptEcho {
            reconcileEchoTail(mic: mic, system: system, systemAdvancing: systemAdvancing,
                              systemSettled: systemSettled, finishing: finishing)
            return
        }
        guard !pendingMic.isEmpty else { return }
        var analysis: (EchoBleedAnalysis, Double)?
        var stillPending: [TranscriptSegment] = []
        for segment in pendingMic {
            if systemAdvancing && segment.end > systemSettled {
                stillPending.append(segment)
                continue
            }
            // A stalled reference cannot explain future mic speech.
            if segment.end <= systemCovered {
                if analysis == nil { analysis = buildAnalysis(mic: mic, system: system) }
                if let (echo, offset) = analysis,
                   EchoSuppression.isBleed(segment, analysis: echo, offset: offset, covered: systemCovered, references: published) {
                    bleedDropped += 1
                    continue
                }
            }
            commit(segment)
        }
        pendingMic = stillPending
    }

    private func reconcileEchoTail(mic: TrackState, system: TrackState, systemAdvancing: Bool,
                                   systemSettled: Double, finishing: Bool) {
        let parameters = configuration.echoSuppression.parameters
        let lookahead = SegmentBuilder.echoGroupGap + Double(max(0, -parameters.minLagFrames)) * parameters.frameSeconds
        var waiting: [TranscriptSegment] = []
        var newIDs: Set<String> = []
        for sentence in pendingMic {
            if systemAdvancing && sentence.end + lookahead > systemSettled {
                waiting.append(sentence)
            } else {
                echoTail.append(sentence)
                newIDs.insert(sentence.id)
            }
        }
        pendingMic = waiting
        guard let first = echoTail.first else { return }
        defer { settleEchoTail(through: finishing ? .infinity : echoTailCutoff) }

        let progress = (micEnd: energyEndSeconds(mic), systemEnd: energyEndSeconds(system), systemSettled: systemSettled)
        guard finishing || !newIDs.isEmpty || echoEvidenceProgress.map({ $0 != progress }) != false else { return }
        echoEvidenceProgress = progress
        let covered = min(progress.micEnd, progress.systemEnd, systemSettled)
        var kept = visibleEchoTail.union(newIDs)
        if covered > first.start, let (analysis, offset) = buildAnalysis(mic: mic, system: system) {
            let candidates = echoTail.filter { $0.start >= offset && $0.end <= covered }
            let references = published.filter { $0.source == .systemAudio && $0.end >= max(offset, first.start - 3) }
            let filtered = SegmentBuilder.filterBleed(candidates, references: references, analysis: analysis,
                                                      offset: offset, covered: covered)
            kept.formUnion(filtered.kept.map(\.id))
            kept.subtract(filtered.suppressed.map(\.id))
        }

        let removed = visibleEchoTail.subtracting(kept)
        if !removed.isEmpty {
            if let from = latestTranscript?.segments.lazy.filter({ removed.contains($0.id) }).map(\.start).min() {
                recordRewrite(from: from)
            }
            published.removeAll { removed.contains($0.id) }
            segmentsDirty = true
        }
        let added = kept.subtracting(visibleEchoTail)
        for sentence in echoTail where added.contains(sentence.id) { commit(sentence, settled: false) }
        visibleEchoTail = kept
    }

    private var echoTailCutoff: Double {
        Double(tracks[.microphone]?.cursor ?? 0) / Self.sampleRate - Self.echoRevisitSeconds
    }

    /// The audio store provides the evidence for final reconciliation beyond the live tail.
    private func settleEchoTail(through cutoff: Double) {
        var settled: [TranscriptSegment] = []
        echoTail.removeAll { sentence in
            guard sentence.end <= cutoff else { return false }
            settled.append(sentence)
            return true
        }
        for sentence in settled where visibleEchoTail.remove(sentence.id) != nil {
            settleForIntelligence(sentence)
        }
    }

    /// Analysis over the shared span of both energy histories; returns it with its time base.
    private func buildAnalysis(mic: TrackState, system: TrackState) -> (EchoBleedAnalysis, Double)? {
        let base = max(mic.energyBase, system.energyBase)
        func slice(_ track: TrackState) -> [Float] {
            let from = base - track.energyBase
            guard from < track.decibels.count else { return [] }
            return Array(track.decibels[from...])
        }
        let parameters = configuration.echoSuppression.parameters
        let micDB = slice(mic)
        let systemDB = slice(system)
        guard !micDB.isEmpty, !systemDB.isEmpty else { return nil }
        let analysis = EchoBleedAnalysis(
            microphone: EchoFrameEnergies(decibels: micDB, frameSeconds: parameters.frameSeconds, floorDB: parameters.floorDB),
            system: EchoFrameEnergies(decibels: systemDB, frameSeconds: parameters.frameSeconds, floorDB: parameters.floorDB),
            parameters: parameters
        )
        return (analysis, Double(base) * parameters.frameSeconds)
    }

    // MARK: - Coverage and publish

    /// Per-source coverage: everything before it is in the draft (or known silent). Monotonic.
    private func updateCoverage() {
        let sr = Self.sampleRate
        let earliestPendingMic = pendingMic.map(\.start).min()
        for source in sources {
            guard var track = tracks[source] else { continue }
            let cursorSeconds = Double(track.cursor) / sr
            var value = min(cursorSeconds, track.transcript.pending.first?.start ?? cursorSeconds)
            if source == .microphone, let earliestPendingMic { value = min(value, earliestPendingMic) }
            track.covered = max(track.covered, max(0, value))
            tracks[source] = track
        }
        // Overall: the slowest live source. A source whose audio stopped growing (failed or
        // removed) is left out so it does not freeze coverage for the rest of the meeting.
        let states = sources.compactMap { tracks[$0] }
        let maxAvailable = states.map(\.available).max() ?? 0
        let lag = Int(configuration.systemStallSeconds * sr)
        let live = states.filter { $0.available > 0 && maxAvailable - $0.available <= lag }
        let candidates = live.isEmpty ? states : live
        let overall = candidates.map(\.covered).min() ?? 0
        coveredOverall = max(coveredOverall, overall)
    }

    private var isIncomplete: Bool { tracks.values.contains(where: \.incomplete) }

    private var completeness: [CaptureSourceID: Bool] {
        tracks.mapValues(\.complete)
    }

    private var coverageBySource: [CaptureSourceID: Double] {
        var result: [CaptureSourceID: Double] = [:]
        for source in sources { result[source] = tracks[source]?.covered ?? 0 }
        return result
    }

    private func snapshot(revision: Int) -> RollingTranscript {
        RollingTranscript(
            sessionID: sessionID,
            revision: revision,
            updatedAt: Date(),
            asrModel: asrModel,
            coveredSecondsBySource: coverageBySource,
            coveredSeconds: coveredOverall,
            segments: SegmentBuilder.merge(published),
            lastRewriteRevision: lastRewriteRevision,
            lastRewriteFromSeconds: lastRewriteFromSeconds,
            rewriteHistory: rewriteHistory,
            rewriteHistoryBaseRevision: rewriteHistoryBase,
            isIncomplete: isIncomplete,
            completeBySource: completeness,
            experimentalMic: echoEnabled && configuration.echoSuppression.parameters.reconcileTranscriptEcho ? true : nil,
            errorMessage: errorMessage
        )
    }

    /// Persists a new revision when something changed and the throttle allows it.
    private func publishIfNeeded(id: MeetingID, epoch passEpoch: Int, caughtUp: Bool, force: Bool = false) async -> Bool {
        updateCoverage()
        let coverage = coverageBySource
        let coverageChanged = coverage != publishedCoverage
        let statusChanged = errorMessage != publishedErrorMessage || isIncomplete != publishedIncomplete
        guard force || segmentsDirty || coverageChanged || statusChanged || pendingRewriteFrom != nil else { return false }

        let now = ContinuousClock.now
        let throttleElapsed = lastPublishAt.map { now - $0 >= .seconds(configuration.publishThrottleSeconds) } ?? true
        let firstSegments = segmentsDirty && !hasPublishedSegments && !published.isEmpty
        guard force || firstSegments || statusChanged || throttleElapsed || (segmentsDirty && caughtUp) else { return false }

        let nextRevision = revision + 1
        let nextRewriteRevision = pendingRewriteFrom != nil ? nextRevision : lastRewriteRevision
        let nextRewriteFrom = pendingRewriteFrom ?? lastRewriteFromSeconds
        // Every rewrite is kept (not only the latest), so a reader that missed several can't
        // have an earlier one hidden by a later one further along the timeline.
        var nextHistory = rewriteHistory
        var nextHistoryBase = rewriteHistoryBase
        if let from = pendingRewriteFrom {
            nextHistory.append(RollingRewrite(revision: nextRevision, fromSeconds: from))
            if nextHistory.count > Self.rewriteHistoryLimit {
                let pruned = nextHistory.prefix(nextHistory.count - Self.rewriteHistoryLimit)
                nextHistoryBase = max(nextHistoryBase, pruned.map(\.revision).max() ?? nextHistoryBase)
                nextHistory.removeFirst(pruned.count)
            }
        }
        let next = RollingTranscript(
            sessionID: sessionID,
            revision: nextRevision,
            updatedAt: Date(),
            asrModel: asrModel,
            coveredSecondsBySource: coverage,
            coveredSeconds: coveredOverall,
            segments: SegmentBuilder.merge(published),
            lastRewriteRevision: nextRewriteRevision,
            lastRewriteFromSeconds: nextRewriteFrom,
            rewriteHistory: nextHistory,
            rewriteHistoryBaseRevision: nextHistoryBase,
            isIncomplete: isIncomplete,
            completeBySource: completeness,
            experimentalMic: echoEnabled && configuration.echoSuppression.parameters.reconcileTranscriptEcho ? true : nil,
            errorMessage: errorMessage
        )
        do {
            try await store.saveRolling(next, for: id)
        } catch {
            // Keep everything dirty (including pendingRewriteFrom); the next pass retries. Never surfaces to capture.
            LVLog.meetings.error("rolling draft save failed")
            return false
        }
        guard passEpoch == epoch else { return false }
        revision = nextRevision
        if pendingRewriteFrom != nil {
            lastRewriteRevision = nextRewriteRevision
            lastRewriteFromSeconds = nextRewriteFrom
            rewriteHistory = nextHistory
            rewriteHistoryBase = nextHistoryBase
            pendingRewriteFrom = nil
        }
        latestTranscript = next
        segmentsDirty = false
        publishedCoverage = coverage
        publishedErrorMessage = next.errorMessage
        publishedIncomplete = next.isIncomplete
        lastPublishAt = now
        if let maxEnd = next.segments.map(\.end).max() {
            hasPublishedSegments = true
            publishedMaxEnd = max(publishedMaxEnd, maxEnd)
        }
        return true
    }

    // MARK: - Live intelligence

    private func runIntelligence(id: MeetingID, epoch passEpoch: Int) async {
        var chaptersChanged = false
        var notes: MeetingNotes?
        if let tracker = chapterTracker {
            let lines = chapterLines
            chapterLines = []
            let settledThrough = echoEnabled && configuration.echoSuppression.parameters.reconcileTranscriptEcho
                ? min(coveredOverall, max(0, min(echoTailCutoff, echoTail.first?.start ?? .infinity)))
                : coveredOverall
            let updated = await tracker.ingest(lines, settledThrough: settledThrough)
            guard passEpoch == epoch else { return }
            if updated != chapters {
                chapters = updated
                chaptersChanged = true
            }
        }
        if let notesGenerator, !notesRequested,
           settledCharacters >= configuration.provisionalTitleMinChars,
           coveredOverall >= configuration.provisionalTitleMinSeconds {
            notesRequested = true
            let stable = published.filter { !visibleEchoTail.contains($0.id) }
            let lines = TranscriptTurnBuilder.build(SegmentBuilder.merge(stable).map(TranscriptTurn.init)).map(\.line)
            notes = await notesGenerator(lines)
            guard passEpoch == epoch else { return }
        }
        guard chaptersChanged || notes != nil, let onUpdate else { return }
        let transcript = latestTranscript ?? snapshot(revision: revision)
        onUpdate(Update(meetingID: id, transcript: transcript, chapters: chaptersChanged ? chapters : nil, provisionalNotes: notes))
    }

    // MARK: - Helpers

    private static func align(_ value: Int, _ frame: Int) -> Int {
        value <= 0 ? 0 : (value / frame) * frame
    }
}

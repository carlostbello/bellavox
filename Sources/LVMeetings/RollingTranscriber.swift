import Foundation
import LVCore
import LVDSP
import os

/// Live rolling transcription of a recording meeting into a durable local draft
/// (`RollingTranscript`), strictly decoupled from capture.
///
/// Each pass tails every track through `MeetingStoring.trackFrameCount` and bounded
/// `readTrack(_:source:frames:)` windows (aligned to 80 ms Parakeet frames), so memory never
/// depends on meeting length:
///
/// - **Windowing**: a track is processed once at least `minNewSeconds` of new audio exist. The
///   window re-reads `contextSeconds` before the cursor and takes up to `targetWindowSeconds`
///   of new audio (`catchupWindowSeconds` in total while catching up), cut at the quietest
///   pause when more audio is waiting.
/// - **Backlog shedding**: more than `maxBacklogSeconds` behind live audio, the cursor jumps to
///   `available - catchupWindowSeconds`, the stale tail is dropped and the draft is marked
///   `isIncomplete` (finalize after Stop still recovers 100% from the tracks).
/// - **Silence**: a window whose new audio is silent (`MeetingChunkLevel`) skips ASR but still
///   advances the coverage watermark.
/// - **Scheduler fairness**: at most one ASR unit is in flight, always at `.meeting` priority
///   with `allowLongForm: false`, so dictation preempts at the next unit boundary.
/// - **Settling**: windows are merged with `RollingSeamMerger`; only closed sentences that end
///   at least `seamMarginSeconds` before the decoded edge are published. Words are never split.
/// - **Echo**: microphone sentences wait while system capture advances. Once published,
///   a microphone sentence stays in the draft even if more system audio arrives.
/// - **Publishing**: `saveRolling` is atomic; it runs at once for the first settled segments,
///   on an error-state change and whenever caught up, otherwise at most every
///   `publishThrottleSeconds`.
/// - **Failure isolation**: model, queue, cancellation and storage errors never throw out of
///   this actor; they set a content-free `errorMessage` and back off. Capture is never touched.
public actor RollingTranscriber {
    public struct Configuration: Sendable, Equatable {
        public var pollInterval: Duration
        public var minNewSeconds: Double
        public var targetWindowSeconds: Double
        public var contextSeconds: Double
        public var seamMarginSeconds: Double
        public var maxBacklogSeconds: Double
        public var catchupWindowSeconds: Double
        public var systemStallSeconds: Double
        public var echoHistorySeconds: Double
        public var publishThrottleSeconds: Double
        public var frameSamples: Int
        public var echoSuppression: EchoSuppression
        public var provisionalTitleMinChars: Int
        public var provisionalTitleMinSeconds: Double
        /// Inter-word pause that closes a sentence.
        public var minPauseSeconds: Double
        /// A sentence longer than this is closed even without punctuation or a pause.
        public var maxSegmentSeconds: Double
        /// Upper bound of the exponential back-off after a model or queue failure, in passes.
        public var maxBackoffPasses: Int
        /// Live chapter window (`MeetingChapterDetector.Configuration.windowSeconds`).
        public var chapterWindowSeconds: Double

        public init(
            pollInterval: Duration = .milliseconds(500),
            minNewSeconds: Double = 3.2,
            targetWindowSeconds: Double = 11.2,
            contextSeconds: Double = 1.6,
            seamMarginSeconds: Double = 1.6,
            maxBacklogSeconds: Double = 120.0,
            catchupWindowSeconds: Double = 14.4,
            systemStallSeconds: Double = 5.0,
            echoHistorySeconds: Double = 180.0,
            publishThrottleSeconds: Double = 2.0,
            frameSamples: Int = 1_280,
            echoSuppression: EchoSuppression = EchoSuppression(),
            provisionalTitleMinChars: Int = 80,
            provisionalTitleMinSeconds: Double = 60.0,
            minPauseSeconds: Double = 0.6,
            maxSegmentSeconds: Double = 30,
            maxBackoffPasses: Int = 20,
            chapterWindowSeconds: Double = 180
        ) {
            self.pollInterval = pollInterval
            self.minNewSeconds = minNewSeconds
            self.targetWindowSeconds = targetWindowSeconds
            self.contextSeconds = contextSeconds
            self.seamMarginSeconds = seamMarginSeconds
            self.maxBacklogSeconds = maxBacklogSeconds
            self.catchupWindowSeconds = catchupWindowSeconds
            self.systemStallSeconds = systemStallSeconds
            self.echoHistorySeconds = echoHistorySeconds
            self.publishThrottleSeconds = publishThrottleSeconds
            self.frameSamples = max(1, frameSamples)
            self.echoSuppression = echoSuppression
            self.provisionalTitleMinChars = provisionalTitleMinChars
            self.provisionalTitleMinSeconds = provisionalTitleMinSeconds
            self.minPauseSeconds = minPauseSeconds
            self.maxSegmentSeconds = maxSegmentSeconds
            self.maxBackoffPasses = max(1, maxBackoffPasses)
            self.chapterWindowSeconds = chapterWindowSeconds
        }
    }

    /// Reported after every publish and whenever live chapters or provisional notes change.
    public struct Update: Sendable, Equatable {
        public let meetingID: MeetingID
        public let transcript: RollingTranscript
        public struct Delta: Sendable, Equatable {
            public let baseRevision: Int
            public let retainedCount: Int
        }
        public let delta: Delta?
        /// Live chapters when they changed in this pass; nil otherwise.
        public let chapters: [MeetingChapter]?
        /// Provisional notes when they were produced in this pass; nil otherwise.
        public let provisionalNotes: MeetingNotes?

        public init(meetingID: MeetingID, transcript: RollingTranscript, chapters: [MeetingChapter]? = nil, provisionalNotes: MeetingNotes? = nil, delta: Delta? = nil) {
            self.meetingID = meetingID
            self.transcript = transcript
            self.delta = delta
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
        /// Samples already transcribed or skipped (always a multiple of `frameSamples`).
        var cursor = 0
        var available = 0
        var level = MeetingChunkLevel.TrackLevel()
        var unavailable = false
        /// Decoded words after the settled watermark, in meeting seconds.
        var tail: [TimedWord] = []
        /// End of the last settled word.
        var settledThrough: Double = 0
        /// Cursor value at the end of the last decoded (not skipped) window, for seam ownership.
        var lastDecodedThrough: Int?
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
    private let merger = RollingSeamMerger()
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
    private var usedIDs: Set<String> = []
    private var pendingMic: [TranscriptSegment] = []
    private var sessionID = UUID()
    private var revision = 0
    private var isIncomplete = false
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
    private var latestDelta: Update.Delta?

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
        tracks = Dictionary(uniqueKeysWithValues: self.sources.map { ($0, TrackState()) })
        published = []
        usedIDs = []
        pendingMic = []
        sessionID = UUID()
        revision = 0
        isIncomplete = false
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
        latestDelta = nil
        LVLog.meetings.info("rolling transcription prepared sources=\(self.sources.count, privacy: .public)")
    }

    /// One bounded processing pass: at most one window per active source (system audio first,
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
            if track.cursor < track.available || track.unavailable { isIncomplete = true }
            settle(&track, source: source, finishing: true)
            tracks[source] = track
        }
        reconcileEcho(finishing: true)
        if await publishIfNeeded(id: id, epoch: passEpoch, caughtUp: true, force: true), let latestTranscript {
            onUpdate?(Update(meetingID: id, transcript: latestTranscript, delta: latestDelta))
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

        if draining { return more }
        reconcileEcho()
        let didPublish = await publishIfNeeded(id: id, epoch: passEpoch, caughtUp: !more)
        guard passEpoch == epoch else { return false }
        if didPublish, let latestTranscript {
            onUpdate?(Update(meetingID: id, transcript: latestTranscript, delta: latestDelta))
        }
        if finishTask == nil { await runIntelligence(id: id, epoch: passEpoch) }
        return more
    }

    // MARK: - One track

    private func step(_ source: CaptureSourceID, id: MeetingID, epoch passEpoch: Int, draining: Bool) async -> StepOutcome {
        let sr = Self.sampleRate
        let frame = configuration.frameSamples
        let available: Int
        do {
            available = Int(clamping: try await store.trackFrameCount(id, source: source))
        } catch StorageError.notFound {
            available = 0
        } catch {
            if passEpoch == epoch { tracks[source]?.unavailable = true }
            return .failed(message: Message.audioUnavailable, backoff: false)
        }
        guard passEpoch == epoch, var track = tracks[source] else { return .idle }
        track.available = available
        track.unavailable = false

        // Backlog shedding: never fall more than `maxBacklogSeconds` behind live audio.
        if !draining, Double(available - track.cursor) > configuration.maxBacklogSeconds * sr {
            let target = Self.align(available - Int(configuration.catchupWindowSeconds * sr), frame)
            if target > track.cursor {
                appendFloorEnergies(&track, throughSample: target)
                if target - track.cursor >= Int(60 * sr) { track.level = MeetingChunkLevel.TrackLevel() }
                track.cursor = target
                track.tail = []
                track.lastDecodedThrough = nil
                track.settledThrough = max(track.settledThrough, Double(target) / sr)
                isIncomplete = true
                LVLog.meetings.info("rolling backlog shed source=\(source.rawValue, privacy: .public)")
            }
        }
        tracks[source] = track

        let minNew = max(frame, Self.align(Int(configuration.minNewSeconds * sr), frame))
        let pending = available - track.cursor
        guard pending >= (draining ? 1 : minNew) else { return .idle }

        let catchingUp = Double(pending) > configuration.catchupWindowSeconds * sr
        let maxNewSeconds = catchingUp
            ? max(configuration.targetWindowSeconds, configuration.catchupWindowSeconds - configuration.contextSeconds)
            : configuration.targetWindowSeconds
        let maxNew = max(minNew, Self.align(Int(maxNewSeconds * sr), frame))
        let newEnd = track.cursor + min(draining ? pending : Self.align(pending, frame), maxNew)
        let contextSamples = Self.align(Int(configuration.contextSeconds * sr), frame)
        let windowStart = max(0, track.cursor - contextSamples)

        let samples: [Float]
        do {
            samples = try await store.readTrack(id, source: source, frames: windowStart..<newEnd)
        } catch {
            if passEpoch == epoch { tracks[source]?.unavailable = true }
            return .failed(message: Message.audioUnavailable, backoff: false)
        }
        guard passEpoch == epoch, var track = tracks[source] else { return .idle }
        let cursorBefore = track.cursor

        var cutEnd = min(newEnd, windowStart + samples.count)
        if !draining { cutEnd = cursorBefore + Self.align(cutEnd - cursorBefore, frame) }
        guard cutEnd > cursorBefore else { return .idle }
        // More audio is waiting: end the window in the quietest pause of its last stretch.
        if cutEnd == newEnd, newEnd < available {
            let searchLower = max(cursorBefore + minNew, newEnd - contextSamples)
            let pauseWindow = Int(0.1 * sr)
            if newEnd - searchLower >= pauseWindow {
                let quiet = windowStart + PauseFinder.quietestPoint(
                    in: samples, range: (searchLower - windowStart)..<(newEnd - windowStart),
                    windowSamples: pauseWindow, hopSamples: 160
                )
                let aligned = ((quiet + frame / 2) / frame) * frame
                cutEnd = min(newEnd, max(cursorBefore + minNew, aligned))
            }
        }
        var window = Array(samples[0..<(cutEnd - windowStart)])
        let newRegion = window[(cursorBefore - windowStart)...]
        if echoEnabled { appendEnergies(&track, region: newRegion, startSample: cursorBefore) }
        let waiting = available - cutEnd >= (draining ? 1 : minNew)
        var level = track.level
        if source == .microphone { level.hear(newRegion) }

        if MeetingChunkLevel.isSilent(newRegion) {
            track.level = level
            track.cursor = cutEnd
            settle(&track, source: source)
            tracks[source] = track
            return .advanced(more: waiting)
        }

        tracks[source] = track
        let job = JobID()
        inFlightJob = job
        if source == .microphone { MeetingChunkLevel.raise(&window, gain: level.gain) }
        let span = AudioSpan(samples: window, start: origin.adding(seconds: Double(windowStart) / sr))
        let result: ASRResult
        do {
            result = try await scheduler.transcribe(
                span, job: job, priority: .meeting,
                options: ASROptions(allowLongForm: false, silenceRMSThreshold: 0)
            )
        } catch {
            if inFlightJob == job { inFlightJob = nil }
            guard passEpoch == epoch else { return .idle }
            return handleASRFailure(error, source: source, skipTo: cutEnd, waiting: waiting, level: level)
        }
        if inFlightJob == job { inFlightJob = nil }
        guard passEpoch == epoch, var track = tracks[source] else { return .idle }

        let offset = Double(windowStart) / sr
        let decoded = result.words.map {
            TimedWord(text: $0.text, start: $0.start + offset, end: $0.end + offset, confidence: $0.confidence)
        }
        let settledThrough = track.settledThrough
        let fresh = decoded.filter { ($0.start + $0.end) / 2 >= settledThrough }
        // Seam ownership: the overlap's midpoint when the previous window ended at this cursor,
        // otherwise (first window, after silence or a backlog jump) the new window owns it all.
        let boundary = track.lastDecodedThrough == cursorBefore
            ? (Double(windowStart) + Double(cursorBefore - windowStart) / 2) / sr
            : Double(windowStart) / sr
        track.tail = merger.merge([
            RollingSeamWindow(ownStart: -.infinity, ownEnd: boundary, words: track.tail),
            RollingSeamWindow(ownStart: boundary, ownEnd: .infinity, words: fresh),
        ])
        track.cursor = cutEnd
        track.level = level
        track.lastDecodedThrough = cutEnd
        settle(&track, source: source)
        tracks[source] = track
        return .advanced(more: waiting)
    }

    private func handleASRFailure(_ error: any Error, source: CaptureSourceID, skipTo end: Int, waiting: Bool, level: MeetingChunkLevel.TrackLevel) -> StepOutcome {
        switch error {
        case is CancellationError, InferenceError.cancelled:
            // Retry the same window on the next pass.
            return .failed(message: nil, backoff: false)
        case is ModelError, InferenceError.schedulerShutDown:
            LVLog.meetings.error("rolling ASR unavailable; backing off")
            return .failed(message: Message.modelUnavailable, backoff: true)
        case InferenceError.queueFull:
            LVLog.meetings.info("rolling ASR queue full; backing off")
            return .failed(message: Message.catchingUp, backoff: true)
        case InferenceError.audioTooShort:
            tracks[source]?.level = level
            skipWindow(source: source, to: end, incomplete: false)
            return .advanced(more: waiting)
        default:
            // Undecodable window: skip it (finalize recovers it) and keep going.
            LVLog.meetings.error("rolling ASR window failed; skipped")
            tracks[source]?.level = level
            skipWindow(source: source, to: end, incomplete: true)
            return .advanced(more: waiting)
        }
    }

    private func skipWindow(source: CaptureSourceID, to end: Int, incomplete: Bool) {
        guard var track = tracks[source] else { return }
        track.cursor = max(track.cursor, end)
        track.lastDecodedThrough = nil
        settle(&track, source: source)
        tracks[source] = track
        if incomplete { isIncomplete = true }
    }

    /// Moves closed sentences that ended before the seam margin out of the tail.
    private func settle(_ track: inout TrackState, source: CaptureSourceID, finishing: Bool = false) {
        let watermark = finishing ? .infinity : Double(track.cursor) / Self.sampleRate - configuration.seamMarginSeconds
        let split = RollingSeamMerger.splitSettled(
            words: track.tail, settledWatermark: watermark,
            minPauseSeconds: configuration.minPauseSeconds, maxSegmentSeconds: configuration.maxSegmentSeconds
        )
        track.tail = split.tail
        for sentence in split.settled {
            guard let last = sentence.last else { continue }
            track.settledThrough = max(track.settledThrough, last.end)
            let segment = makeSegment(sentence, source: source)
            if source == .microphone && echoEnabled {
                pendingMic.append(segment)
            } else {
                commit(segment)
            }
        }
    }

    private func makeSegment(_ words: [TimedWord], source: CaptureSourceID) -> TranscriptSegment {
        let first = words.first?.start ?? 0
        let last = words.last?.end ?? first
        var id = SegmentBuilder.segmentID(source: source, start: first)
        if usedIDs.contains(id) {
            var k = 1
            while usedIDs.contains("\(id)~\(k)") { k += 1 }
            id = "\(id)~\(k)"
        }
        usedIDs.insert(id)
        return TranscriptSegment(
            id: id, source: source, attribution: source == .microphone ? DiarizationAlignment.microphone : .unknown(source), start: first, end: max(first, last),
            text: words.map(\.text).joined(separator: " "), words: words
        )
    }

    private func commit(_ segment: TranscriptSegment) {
        if hasPublishedSegments, segment.end <= publishedMaxEnd {
            pendingRewriteFrom = min(pendingRewriteFrom ?? segment.start, segment.start)
        }
        published.append(segment)
        segmentsDirty = true
        settledCharacters += segment.text.count
        if chapterTracker != nil { chapterLines.append(MeetingTranscriptLine(segment)) }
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

    private func appendFloorEnergies(_ track: inout TrackState, throughSample end: Int) {
        guard echoEnabled else { return }
        let parameters = configuration.echoSuppression.parameters
        let frameSamples = max(1, Int((parameters.frameSeconds * Self.sampleRate).rounded()))
        let endFrame = end / frameSamples
        let current = track.energyBase + track.decibels.count
        guard endFrame > current else { return }
        placeEnergies(&track, startFrame: current, decibels: [Float](repeating: parameters.floorDB, count: endFrame - current), floor: parameters.floorDB)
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
    /// sentence, decides whether to wait for the system track. Published sentences are immutable.
    private func reconcileEcho(finishing: Bool = false) {
        guard echoEnabled, let mic = tracks[.microphone], let system = tracks[.systemAudio] else {
            pendingMic.forEach(commit)
            pendingMic = []
            return
        }
        guard !pendingMic.isEmpty else { return }
        let systemAdvancing = !finishing && !system.unavailable
            && Double(mic.available - system.available) <= configuration.systemStallSeconds * Self.sampleRate
        let systemCursor = Double(system.cursor) / Self.sampleRate
        let systemSettled = min(systemCursor, system.tail.first?.start ?? systemCursor)
        let systemCovered = energyEndSeconds(system)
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
                if let (echo, offset) = analysis, segment.start >= offset,
                   echo.classify(start: segment.start - offset, end: segment.end - offset).isBleed {
                    bleedDropped += 1
                    continue
                }
            }
            commit(segment)
        }
        pendingMic = stillPending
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
            var value = min(cursorSeconds, track.tail.first?.start ?? cursorSeconds)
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
            errorMessage: errorMessage
        )
    }

    /// Persists a new revision when something changed and the throttle allows it.
    private func publishIfNeeded(id: MeetingID, epoch passEpoch: Int, caughtUp: Bool, force: Bool = false) async -> Bool {
        updateCoverage()
        let coverage = coverageBySource
        let coverageChanged = coverage != publishedCoverage
        let statusChanged = errorMessage != publishedErrorMessage || isIncomplete != publishedIncomplete
        guard segmentsDirty || coverageChanged || statusChanged || pendingRewriteFrom != nil else { return false }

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
        if let previous = latestTranscript {
            let retained = zip(previous.segments, next.segments).prefix { $0 == $1 }.count
            latestDelta = Update.Delta(baseRevision: previous.revision, retainedCount: retained)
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
            let updated = await tracker.ingest(lines, settledThrough: coveredOverall)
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
            let lines = TranscriptTurnBuilder.build(SegmentBuilder.merge(published).map(TranscriptTurn.init)).map(\.line)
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

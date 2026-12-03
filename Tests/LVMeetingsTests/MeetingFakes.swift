import Foundation
import LVCore
import LVTestSupport
@testable import LVMeetings

actor MemoryTrackWriter: TrackWriting {
    let source: CaptureSourceID
    private(set) var chunks: [PCMChunk] = []
    private(set) var gaps: [TimelineGap] = []
    private(set) var closed = false
    init(source: CaptureSourceID) { self.source = source }
    func append(_ chunk: PCMChunk) async throws { chunks.append(chunk) }
    func mark(_ gap: TimelineGap) async throws { gaps.append(gap) }
    func close() async throws -> TrackSummary {
        closed = true
        return TrackSummary(source: source, sampleCount: Int64(chunks.reduce(0) { $0 + $1.samples.count }), gaps: gaps)
    }
}

/// Lock handle for `MemoryMeetingStore`: releasing it frees the meeting's `active.lock`.
final class MemoryLockHandle: MeetingLockHandle {
    let id: MeetingID
    let token: UUID
    let store: MemoryMeetingStore
    init(id: MeetingID, token: UUID, store: MemoryMeetingStore) {
        self.id = id
        self.token = token
        self.store = store
    }
    func release() async { await store.releaseLock(id, token: token) }
}

/// In-memory `MeetingStoring` for meeting tests.
actor MemoryMeetingStore: MeetingStoring {
    private(set) var headers: [MeetingID: MeetingHeader] = [:]
    private(set) var tracks: [MeetingID: [CaptureSourceID: [Float]]] = [:]
    private(set) var derived: [MeetingID: DerivedTranscript] = [:]
    private(set) var edits: [MeetingID: MeetingEdits] = [:]
    private(set) var writers: [CaptureSourceID: MemoryTrackWriter] = [:]
    private(set) var publishCount = 0
    private(set) var headerUpdates = 0
    private(set) var rolling: [MeetingID: RollingTranscript] = [:]
    /// Every successful `saveRolling`, in order.
    private(set) var rollingSaves: [RollingTranscript] = []
    private(set) var locks: [MeetingID: UUID] = [:]
    private(set) var lockAcquisitions = 0
    private(set) var lockReleases = 0
    private(set) var frameCountCalls = 0
    private(set) var audioPurges: [Date] = []
    /// Injected failures.
    var trackWriterError: (any Error)?
    var readError: (any Error)?
    var frameCountError: (any Error)?
    var saveRollingError: (any Error)?

    func setTrackWriterError(_ error: (any Error)?) { trackWriterError = error }
    func setReadError(_ error: (any Error)?) { readError = error }
    func setFrameCountError(_ error: (any Error)?) { frameCountError = error }
    func setSaveRollingError(_ error: (any Error)?) { saveRollingError = error }

    /// Grows a track (simulates the capture writer appending while a meeting records).
    func append(_ samples: [Float], to id: MeetingID, source: CaptureSourceID) {
        tracks[id, default: [:]][source, default: []] += samples
    }

    func trackFrameCount(_ id: MeetingID, source: CaptureSourceID) async throws -> Int64 {
        frameCountCalls += 1
        if let frameCountError { throw frameCountError }
        return Int64(tracks[id]?[source]?.count ?? 0)
    }

    func saveRolling(_ transcript: RollingTranscript, for id: MeetingID) async throws {
        if let saveRollingError { throw saveRollingError }
        rolling[id] = transcript
        rollingSaves.append(transcript)
    }

    func loadRolling(_ id: MeetingID) async throws -> RollingTranscript? { rolling[id] }

    func acquireActiveLock(_ id: MeetingID) async throws -> (any MeetingLockHandle)? {
        guard locks[id] == nil else { return nil }
        let token = UUID()
        locks[id] = token
        lockAcquisitions += 1
        return MemoryLockHandle(id: id, token: token, store: self)
    }

    func releaseLock(_ id: MeetingID, token: UUID) {
        guard locks[id] == token else { return }
        locks[id] = nil
        lockReleases += 1
    }

    func isActiveLockHeld(_ id: MeetingID) async -> Bool { locks[id] != nil }

    func purgeAudioTracks(olderThan cutoff: Date) async throws {
        audioPurges.append(cutoff)
        for (id, header) in headers where header.endedAt != nil && header.createdAt < cutoff && locks[id] == nil {
            tracks[id] = nil
        }
    }

    func seed(header: MeetingHeader, tracks: [CaptureSourceID: [Float]], derived: DerivedTranscript? = nil) {
        headers[header.id] = header
        self.tracks[header.id] = tracks
        if let derived { self.derived[header.id] = derived }
    }

    func create(_ header: MeetingHeader) async throws { headers[header.id] = header }
    func updateHeader(_ header: MeetingHeader) async throws {
        headers[header.id] = header
        headerUpdates += 1
    }
    func trackWriter(_ id: MeetingID, source: CaptureSourceID, origin: HostTime) async throws -> any TrackWriting {
        if let trackWriterError { throw trackWriterError }
        let writer = MemoryTrackWriter(source: source)
        writers[source] = writer
        return writer
    }
    /// Whole-track reads and windowed reads, for memory-behaviour assertions.
    private(set) var fullReads = 0
    private(set) var rangedReads: [Range<Int>] = []
    func readTrack(_ id: MeetingID, source: CaptureSourceID) async throws -> [Float] {
        if let readError { throw readError }
        guard let samples = tracks[id]?[source] else { throw StorageError.notFound("track") }
        fullReads += 1
        return samples
    }
    func readTrack(_ id: MeetingID, source: CaptureSourceID, frames: Range<Int>) async throws -> [Float] {
        if let readError { throw readError }
        guard let samples = tracks[id]?[source] else { throw StorageError.notFound("track") }
        rangedReads.append(frames)
        let lower = min(max(0, frames.lowerBound), samples.count)
        return Array(samples[lower..<min(max(lower, frames.upperBound), samples.count)])
    }
    func publishDerived(_ transcript: DerivedTranscript, for id: MeetingID) async throws {
        derived[id] = transcript
        publishCount += 1
    }
    func loadDocument(_ id: MeetingID) async throws -> MeetingDocument {
        guard let header = headers[id] else { throw StorageError.notFound("meeting") }
        return MeetingDocument(header: header, derived: derived[id], edits: edits[id] ?? MeetingEdits(), trackURLs: [:], rolling: rolling[id], isRecordingActive: locks[id] != nil)
    }
    func saveEdits(_ edits: MeetingEdits, for id: MeetingID) async throws { self.edits[id] = edits }
    func list() async throws -> [MeetingHeader] { Array(headers.values) }
    func delete(_ id: MeetingID) async throws {
        headers[id] = nil
        tracks[id] = nil
        derived[id] = nil
        edits[id] = nil
        rolling[id] = nil
    }
    func purge(olderThan: Date) async throws {}
}

/// Scripted meeting capture: yields events on start, finishes the stream on stop.
actor ScriptedMeetingCapture: MeetingCapturing {
    let events: [SourcedCaptureEvent]
    let startError: CaptureError?
    private var continuation: AsyncStream<SourcedCaptureEvent>.Continuation?
    private(set) var requested: Set<CaptureSourceID> = []
    private(set) var stopped = false

    init(events: [SourcedCaptureEvent], startError: CaptureError? = nil) {
        self.events = events
        self.startError = startError
    }

    func start(sources: Set<CaptureSourceID>) async throws -> AsyncStream<SourcedCaptureEvent> {
        if let startError { throw startError }
        requested = sources
        let (stream, continuation) = AsyncStream<SourcedCaptureEvent>.makeStream()
        for event in events { continuation.yield(event) }
        self.continuation = continuation
        return stream
    }

    func stop() async {
        stopped = true
        continuation?.finish()
        continuation = nil
    }

    /// Yields more events into the running stream.
    func send(_ more: [SourcedCaptureEvent]) {
        for event in more { continuation?.yield(event) }
    }
}

/// Scheduler whose diarizer fails with `diarizerError` (default: not provisioned).
actor MissingDiarizerScheduler: InferenceScheduling {
    let diarizerError: any Error
    private(set) var transcribeCalls = 0
    private(set) var diarizeCalls = 0
    init(diarizerError: any Error = ModelError.missingFile(component: "sortformer-v2", path: "SortformerNvidiaHigh_v2.mlmodelc/coremldata.bin")) {
        self.diarizerError = diarizerError
    }
    func transcribe(_ audio: AudioSpan, job: JobID, priority: InferencePriority, options: ASROptions) async throws -> ASRResult {
        transcribeCalls += 1
        return ASRResult(text: "hello", words: [TimedWord(text: "hello", start: 0, end: 0.4, confidence: 0.9)], meanConfidence: 0.9)
    }
    func diarize(_ audio: AudioSpan, job: JobID, options: DiarizationOptions, progress: @escaping @Sendable (Double) -> Void) async throws -> DiarizationResult {
        diarizeCalls += 1
        throw diarizerError
    }
    func cancel(_ job: JobID) async {}
    func prewarm(_ kinds: Set<ModelKind>) async {}
    nonisolated func statusUpdates() -> AsyncStream<SchedulerStatus> { AsyncStream { $0.finish() } }
    func shutdown() async {}
}

enum MeetingFixtures {
    static let origin = HostTime(nanos: 10_000_000_000)

    static func word(_ text: String, _ start: Double, _ end: Double) -> TimedWord {
        TimedWord(text: text, start: start, end: end, confidence: 0.9)
    }

    static let words: [TimedWord] = [
        word("Hello", 0.0, 0.4), word("there.", 0.5, 0.9),
        word("How", 3.0, 3.3), word("are", 3.4, 3.6), word("you?", 3.7, 4.0),
    ]

    static func header(sources: [CaptureSourceID], gaps: [CaptureSourceID: [TimelineGap]] = [:]) -> MeetingHeader {
        MeetingHeader(title: "Weekly sync", createdAt: Date(timeIntervalSince1970: 1_700_000_000), origin: origin, sources: sources, gaps: gaps)
    }

    static let asrModel = ModelDescriptor(kind: .asr, assetSetId: "test", componentId: "parakeet", revision: "r1")
    static let diarizerModel = ModelDescriptor(kind: .diarizer, assetSetId: "test", componentId: "sortformer", revision: "r2")

    /// Words before 2.5 s -> slot 0, after -> slot 1.
    static let splitAttributor: WordAttributor = { words, _, source in
        words.map { .speaker(SpeakerKey(source: source, slot: $0.start < 2.5 ? 0 : 1)) }
    }
}

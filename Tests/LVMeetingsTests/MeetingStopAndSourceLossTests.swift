import Foundation
import LVCore
import LVTestSupport
import Testing
@testable import LVMeetings

/// Writer whose every append takes `delay`: slow, but always making progress.
actor SlowTrackWriter: TrackWriting {
    let source: CaptureSourceID
    let delay: Duration
    private(set) var chunks: [PCMChunk] = []
    private(set) var gaps: [TimelineGap] = []
    private(set) var closed = false
    init(source: CaptureSourceID, delay: Duration) {
        self.source = source
        self.delay = delay
    }
    func append(_ chunk: PCMChunk) async throws {
        // Not cancellation-aware on purpose: a real disk write does not stop when asked.
        let deadline = ContinuousClock.now + delay
        while ContinuousClock.now < deadline { await Task.yield() }
        chunks.append(chunk)
    }
    func mark(_ gap: TimelineGap) async throws { gaps.append(gap) }
    func close() async throws -> TrackSummary {
        closed = true
        return TrackSummary(source: source, sampleCount: Int64(chunks.reduce(0) { $0 + $1.samples.count }), gaps: gaps)
    }
}

/// Writer that accepts `okChunks` appends, then hangs forever on the next one (until `release`).
actor WedgedTrackWriter: TrackWriting {
    let source: CaptureSourceID
    let okChunks: Int
    private(set) var chunks: [PCMChunk] = []
    private(set) var closed = false
    private(set) var hung = false
    private var parked: [CheckedContinuation<Void, Never>] = []
    init(source: CaptureSourceID, okChunks: Int) {
        self.source = source
        self.okChunks = okChunks
    }
    func append(_ chunk: PCMChunk) async throws {
        if chunks.count >= okChunks {
            hung = true
            await withCheckedContinuation { parked.append($0) }
            return
        }
        chunks.append(chunk)
    }
    func mark(_ gap: TimelineGap) async throws {}
    func close() async throws -> TrackSummary {
        closed = true
        return TrackSummary(source: source, sampleCount: Int64(chunks.reduce(0) { $0 + $1.samples.count }), gaps: [])
    }
    func release() {
        for continuation in parked { continuation.resume() }
        parked = []
    }
}

/// Memory store whose track writers come from `makeWriter`.
actor CustomWriterMeetingStore: MeetingStoring {
    private(set) var headers: [MeetingID: MeetingHeader] = [:]
    private(set) var writers: [CaptureSourceID: any TrackWriting] = [:]
    let makeWriter: @Sendable (CaptureSourceID) -> any TrackWriting
    init(makeWriter: @escaping @Sendable (CaptureSourceID) -> any TrackWriting) { self.makeWriter = makeWriter }
    func create(_ header: MeetingHeader) async throws { headers[header.id] = header }
    func updateHeader(_ header: MeetingHeader) async throws { headers[header.id] = header }
    func trackWriter(_ id: MeetingID, source: CaptureSourceID, origin: HostTime) async throws -> any TrackWriting {
        let writer = makeWriter(source)
        writers[source] = writer
        return writer
    }
    func readTrack(_ id: MeetingID, source: CaptureSourceID) async throws -> [Float] { throw StorageError.notFound("track") }
    func readTrack(_ id: MeetingID, source: CaptureSourceID, frames: Range<Int>) async throws -> [Float] { throw StorageError.notFound("track") }
    func publishDerived(_ transcript: DerivedTranscript, for id: MeetingID) async throws {}
    func loadDocument(_ id: MeetingID) async throws -> MeetingDocument {
        guard let header = headers[id] else { throw StorageError.notFound("meeting") }
        return MeetingDocument(header: header, derived: nil, edits: MeetingEdits(), trackURLs: [:])
    }
    func saveEdits(_ edits: MeetingEdits, for id: MeetingID) async throws {}
    func list() async throws -> [MeetingHeader] { Array(headers.values) }
    func delete(_ id: MeetingID) async throws { headers[id] = nil }
    func purge(olderThan: Date) async throws {}
}

@Suite struct MeetingStopDrainTests {
    static let origin = MeetingFixtures.origin

    static func micChunk(_ i: Int) -> SourcedCaptureEvent {
        SourcedCaptureEvent(source: .microphone, event: .audio(PCMChunk(
            samples: [Float](repeating: 0.2, count: 160), start: origin.adding(seconds: Double(i) * 0.01))))
    }

    /// Astra's reproduction: stop while a slow writer still has a long queue (chunks, then an
    /// overflow gap, then a system-audio failure). Draining takes far longer than
    /// `stopDrainTimeout`, but every event completes in time, so nothing may be discarded.
    @Test func stopDrainsASlowWriterPastTheTimeoutWithoutTruncation() async throws {
        let chunkCount = 120
        let overflow = TimelineGap(start: Self.origin.adding(seconds: 1.2), end: Self.origin.adding(seconds: 1.5), reason: .overflow)
        var events = (0..<chunkCount).map(Self.micChunk)
        events.append(SourcedCaptureEvent(source: .microphone, event: .gap(overflow)))
        events.append(SourcedCaptureEvent(source: .systemAudio, event: .failed(.tapCreationFailed(status: -1))))
        let store = CustomWriterMeetingStore { SlowTrackWriter(source: $0, delay: .milliseconds(3)) }
        let capture = ScriptedMeetingCapture(events: events)
        let timeout = Duration.milliseconds(50)
        let session = MeetingSession(store: store, capture: capture, clock: ManualClock(start: Self.origin), stopDrainTimeout: timeout)

        try await session.start(title: "Slow disk")
        let started = ContinuousClock.now
        let summary = try await session.stop()
        let elapsed = ContinuousClock.now - started

        #expect(elapsed > timeout * 2, "the drain should really have outlived the fixed timeout")
        let mic = try #require(await store.writers[.microphone] as? SlowTrackWriter)
        #expect(await mic.chunks.count == chunkCount)
        #expect(await mic.gaps == [overflow])
        #expect(await mic.closed)
        #expect(summary.header.gaps[.microphone] == [overflow])
        #expect(summary.issues == [.captureFailed(.systemAudio, .tapCreationFailed(status: -1))])
        #expect(summary.header.sources == [.microphone])
        #expect(summary.tracks.first { $0.source == .microphone }?.sampleCount == Int64(chunkCount * 160))
        #expect(!summary.stoppedForSourceLoss)
        #expect(await session.state == .idle)
    }

    /// A writer that never returns: stop must still finish (no hang) and must say the tail was
    /// lost instead of returning `issues: []`.
    @Test func stopGivesUpOnAWedgedWriterAndReportsWriteFailed() async throws {
        var events = [SourcedCaptureEvent(source: .systemAudio, event: .audio(PCMChunk(samples: [0.1, 0.2], start: Self.origin)))]
        events.append(contentsOf: (0..<20).map(Self.micChunk))
        events.append(SourcedCaptureEvent(source: .systemAudio, event: .audio(PCMChunk(samples: [0.1, 0.2], start: Self.origin.adding(seconds: 1)))))
        let store = CustomWriterMeetingStore { source in
            if source == .microphone { return WedgedTrackWriter(source: source, okChunks: 3) as any TrackWriting }
            return MemoryTrackWriter(source: source)
        }
        let capture = ScriptedMeetingCapture(events: events)
        let session = MeetingSession(store: store, capture: capture, clock: ManualClock(start: Self.origin), stopDrainTimeout: .milliseconds(50))

        try await session.start(title: "Wedged disk")
        let mic = try #require(await store.writers[.microphone] as? WedgedTrackWriter)
        try await MeetingSessionTests.waitUntil { await mic.hung }

        let started = ContinuousClock.now
        let summary = try await session.stop()
        #expect(ContinuousClock.now - started < .seconds(3))
        #expect(summary.issues.contains(.writeFailed(.microphone)))
        #expect(summary.issues.contains(.writeFailed(.systemAudio)))
        #expect(!summary.issues.isEmpty)
        // Audio from before the stall is kept: both sources stay in the meeting.
        #expect(summary.header.sources == [.microphone, .systemAudio])
        #expect(summary.header.endedAt != nil)
        #expect(await mic.closed)
        #expect(await session.state == .idle)

        // The writer coming back later must not disturb the finished (or a new) recording.
        try await session.start(title: "Next", sources: [.systemAudio])
        await mic.release()
        try await Task.sleep(for: .milliseconds(20))
        let next = try await session.stop()
        #expect(next.issues.isEmpty)
    }
}

@Suite struct MeetingTotalSourceLossTests {
    static let origin = MeetingFixtures.origin

    @Test func bothSourcesFailingAtStartStopsTheSession() async throws {
        let events = [
            SourcedCaptureEvent(source: .microphone, event: .failed(.noInputDevice)),
            SourcedCaptureEvent(source: .systemAudio, event: .failed(.systemAudioPermissionDenied)),
        ]
        let store = MemoryMeetingStore()
        let session = MeetingSession(store: store, capture: ScriptedMeetingCapture(events: events), clock: ManualClock(start: Self.origin))
        let id = try await session.start(title: "Nothing to hear")

        try await MeetingSessionTests.waitUntil { await session.state == .idle }
        let summary = try #require(await session.lastStopSummary)
        #expect(summary.header.id == id)
        #expect(summary.stoppedForSourceLoss)
        #expect(summary.issues == [.captureFailed(.microphone, .noInputDevice), .captureFailed(.systemAudio, .systemAudioPermissionDenied)])
        #expect(summary.header.sources.isEmpty)
        #expect(summary.sourceLosses == [.notRecorded(.microphone), .notRecorded(.systemAudio)])
        #expect(await store.headers[id]?.endedAt != nil)
        #expect(await store.writers[.microphone]?.closed == true)
        #expect(await store.writers[.systemAudio]?.closed == true)
        await #expect(throws: MeetingSessionError.notRecording) { try await session.stop() }
    }

    @Test func failedMicrophoneRetapKeepsWritingSystemAudio() async throws {
        let store = MemoryMeetingStore()
        let chunk = PCMChunk(samples: Signals.sine(frequency: 220, seconds: 0.2), start: Self.origin)
        let microphone = SourcedCaptureEvent(source: .microphone, event: .audio(chunk))
        let capture = ScriptedMeetingCapture(events: [microphone])
        let session = MeetingSession(store: store, capture: capture, clock: ManualClock(start: Self.origin))
        _ = try await session.start(title: "Microphone route change")
        let mic = try #require(await store.writers[.microphone])
        let system = try #require(await store.writers[.systemAudio])
        try await MeetingSessionTests.waitUntil { await mic.chunks.count == 1 }
        let failure = SourcedCaptureEvent(source: .microphone, event: .failed(.engineStartFailed(status: -50)))
        let audio = PCMChunk(samples: Signals.sine(frequency: 330, seconds: 0.2), start: Self.origin)
        await capture.send([failure, failure, microphone, SourcedCaptureEvent(source: .systemAudio, event: .audio(audio))])
        try await MeetingSessionTests.waitUntil { await system.chunks.count == 1 }
        guard case .recording(_, let active, _) = await session.state else {
            Issue.record("Healthy system track stopped")
            return
        }
        #expect(active == [.systemAudio])
        let summary = try await session.stop()
        #expect(!summary.stoppedForSourceLoss)
        #expect(summary.issues == [.captureFailed(.microphone, .engineStartFailed(status: -50))])
        #expect(await mic.chunks.count == 1)
        #expect(await system.chunks.first?.samples == audio.samples)
    }

    @Test func bothSourcesFailingMidMeetingStopsAndKeepsEarlierAudio() async throws {
        let events = [
            SourcedCaptureEvent(source: .microphone, event: .audio(PCMChunk(samples: Signals.sine(frequency: 220, seconds: 0.2), start: Self.origin))),
            SourcedCaptureEvent(source: .systemAudio, event: .audio(PCMChunk(samples: Signals.sine(frequency: 330, seconds: 0.2), start: Self.origin))),
        ]
        let store = MemoryMeetingStore()
        let capture = ScriptedMeetingCapture(events: events)
        let session = MeetingSession(store: store, capture: capture, clock: ManualClock(start: Self.origin))
        var updates = await session.stateUpdates().makeAsyncIterator()
        let id = try await session.start(title: "Lost everything")
        let mic = try #require(await store.writers[.microphone])
        let system = try #require(await store.writers[.systemAudio])
        try await MeetingSessionTests.waitUntil {
            let micCount = await mic.chunks.count
            let systemCount = await system.chunks.count
            return micCount == 1 && systemCount == 1
        }

        await capture.send([SourcedCaptureEvent(source: .systemAudio, event: .failed(.tapCreationFailed(status: 7)))])
        try await MeetingSessionTests.waitUntil {
            if case .recording(_, let active, _) = await session.state { return active == [.microphone] }
            return false
        }
        #expect(await session.lastStopSummary == nil)
        await capture.send([SourcedCaptureEvent(source: .microphone, event: .failed(.noInputDevice))])

        try await MeetingSessionTests.waitUntil { await session.state == .idle }
        let summary = try #require(await session.lastStopSummary)
        #expect(summary.header.id == id)
        #expect(summary.stoppedForSourceLoss)
        #expect(summary.issues == [.captureFailed(.systemAudio, .tapCreationFailed(status: 7)), .captureFailed(.microphone, .noInputDevice)])
        #expect(summary.header.sources == [.microphone, .systemAudio])
        #expect(summary.sourceLosses == [.partial(.microphone), .partial(.systemAudio)])
        #expect(await mic.closed)
        #expect(await system.closed)
        #expect(await store.headers[id]?.endedAt != nil)

        // The session never claimed to keep recording with no sources: the zero-source state is
        // followed by stopping and idle.
        var seen: [MeetingSessionState] = []
        while let state = await updates.next() {
            seen.append(state)
            if state == .idle, seen.count > 1 { break }
        }
        let zeroSourceIndex = seen.firstIndex {
            if case .recording(_, let active, _) = $0 { return active.isEmpty }
            return false
        }
        if let zeroSourceIndex {
            #expect(seen[(zeroSourceIndex + 1)...].first == .stopping(id))
        }
        #expect(seen.last == .idle)
    }
}

/// Saves block until released, one at a time, so tests can interleave loads with saves.
actor GatedEditsStore: MeetingStoring {
    private let header: MeetingHeader
    private let derived: DerivedTranscript
    private(set) var edits = MeetingEdits()
    private var parked: [CheckedContinuation<Void, Never>] = []
    var pendingSaves: Int { parked.count }

    init(header: MeetingHeader, derived: DerivedTranscript) {
        self.header = header
        self.derived = derived
    }

    func releaseNextSave() {
        guard !parked.isEmpty else { return }
        parked.removeFirst().resume()
    }

    func saveEdits(_ edits: MeetingEdits, for id: MeetingID) async throws {
        await withCheckedContinuation { parked.append($0) }
        self.edits = edits
    }
    func loadDocument(_ id: MeetingID) async throws -> MeetingDocument {
        MeetingDocument(header: header, derived: derived, edits: edits, trackURLs: [:])
    }
    func create(_ header: MeetingHeader) async throws {}
    func updateHeader(_ header: MeetingHeader) async throws {}
    func trackWriter(_ id: MeetingID, source: CaptureSourceID, origin: HostTime) async throws -> any TrackWriting { MemoryTrackWriter(source: source) }
    func readTrack(_ id: MeetingID, source: CaptureSourceID) async throws -> [Float] { [] }
    func readTrack(_ id: MeetingID, source: CaptureSourceID, frames: Range<Int>) async throws -> [Float] { [] }
    func publishDerived(_ transcript: DerivedTranscript, for id: MeetingID) async throws {}
    func list() async throws -> [MeetingHeader] { [header] }
    func delete(_ id: MeetingID) async throws {}
    func purge(olderThan: Date) async throws {}
}

@Suite struct MeetingEditorLoadRaceTests {
    /// Fable P2 #1: an edit that lands while `load` waits for an in-flight save must survive the
    /// reload, even though the disk still has only the older save.
    @Test func editDuringLoadsSaveWaitIsNotOverwrittenByTheStaleRead() async throws {
        let model = DocumentFixtures.model()
        let store = GatedEditsStore(header: model.header, derived: try #require(model.derived))
        let editor = MeetingEditor(store: store, meeting: model.header.id)
        _ = try await editor.load()

        let first = Task { try await editor.perform(.deleteSegment(segmentID: "microphone-0")) }
        try await MeetingSessionTests.waitUntil { await store.pendingSaves == 1 }
        let reload = Task { try await editor.load() }
        try await Task.sleep(for: .milliseconds(30))   // let the reload park on the first save
        let second = Task { try await editor.perform(.deleteSegment(segmentID: "systemAudio-2000")) }
        // The second edit commits in memory before it suspends; its save queues behind the first.
        try await Task.sleep(for: .milliseconds(30))

        await store.releaseNextSave()                   // disk now has only the first delete
        let reloaded = try await reload.value
        #expect(reloaded.edits.deletedSegments == ["microphone-0", "systemAudio-2000"])

        try await MeetingSessionTests.waitUntil { await store.pendingSaves == 1 }
        await store.releaseNextSave()
        _ = try await first.value
        _ = try await second.value
        #expect(await store.edits.deletedSegments == ["microphone-0", "systemAudio-2000"])
    }
}

/// Appends succeed immediately, but `close()` hangs forever (simulates a stalled final fsync).
private actor HangOnCloseWriter: TrackWriting {
    let source: CaptureSourceID
    private(set) var appendedChunks = 0

    init(source: CaptureSourceID) { self.source = source }

    func append(_ chunk: PCMChunk) async throws { appendedChunks += 1 }
    func mark(_ gap: TimelineGap) async throws {}
    func close() async throws -> TrackSummary {
        try await Task.sleep(for: .seconds(600))
        return TrackSummary(source: source, sampleCount: 0, gaps: [])
    }
}

private actor HangOnCloseStore: MeetingStoring {
    private var headers: [MeetingID: MeetingHeader] = [:]
    private(set) var writers: [CaptureSourceID: HangOnCloseWriter] = [:]
    private(set) var updatedHeaders: [MeetingHeader] = []

    func create(_ header: MeetingHeader) async throws { headers[header.id] = header }
    func updateHeader(_ header: MeetingHeader) async throws {
        headers[header.id] = header
        updatedHeaders.append(header)
    }
    func trackWriter(_ id: MeetingID, source: CaptureSourceID, origin: HostTime) async throws -> any TrackWriting {
        let w = HangOnCloseWriter(source: source)
        writers[source] = w
        return w
    }
    func readTrack(_ id: MeetingID, source: CaptureSourceID) async throws -> [Float] { [] }
    func readTrack(_ id: MeetingID, source: CaptureSourceID, frames: Range<Int>) async throws -> [Float] { [] }
    func publishDerived(_ transcript: DerivedTranscript, for id: MeetingID) async throws {}
    func loadDocument(_ id: MeetingID) async throws -> MeetingDocument {
        MeetingDocument(header: headers[id]!, derived: nil, edits: MeetingEdits(), trackURLs: [:])
    }
    func list() async throws -> [MeetingHeader] { Array(headers.values) }
    func delete(_ id: MeetingID) async throws { headers[id] = nil }
    func purge(olderThan: Date) async throws {}
    func saveEdits(_ edits: MeetingEdits, for id: MeetingID) async throws {}
}

@Suite struct MeetingCloseTimeoutTests {
    /// Astra P1: appends succeed and the stream drains cleanly, then `close()` hangs.
    /// Stop must still return within `stopDrainTimeout`, save the final header, and report `.writeFailed`.
    @Test func stopReportsWriteFailedWhenCloseHangsAfterSuccessfulAppends() async throws {
        let store = HangOnCloseStore()
        let clock = ManualClock()
        let chunk = PCMChunk(samples: [Float](repeating: 0.25, count: 160), start: clock.now())
        let capture = ScriptedMeetingCapture(events: [.init(source: .microphone, event: .audio(chunk))])
        let session = MeetingSession(store: store, capture: capture, clock: clock, stopDrainTimeout: .milliseconds(80))

        _ = try await session.start(title: "Hung Close", sources: [.microphone])
        try await MeetingSessionTests.waitUntil {
            await store.writers[.microphone]?.appendedChunks == 1
        }

        let startedStop = ContinuousClock.now
        let summary = try await session.stop()
        let elapsed = ContinuousClock.now - startedStop

        #expect(elapsed < .seconds(2))
        #expect(summary.issues.contains(.writeFailed(.microphone)))
        #expect(summary.header.endedAt != nil)
        #expect(await store.updatedHeaders.last?.endedAt != nil)
        #expect(await session.state == MeetingSessionState.idle)
    }
}

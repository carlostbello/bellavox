import Foundation
import LVCore
import LVTestSupport
import Testing
@testable import LVMeetings

@Suite struct MeetingSessionLockTests {
    private func chunkEvent(_ source: CaptureSourceID) -> SourcedCaptureEvent {
        SourcedCaptureEvent(source: source, event: .audio(PCMChunk(samples: [Float](repeating: 0.1, count: 1_600), start: MeetingFixtures.origin)))
    }

    @Test func lockIsHeldWhileRecordingAndReleasedAfterStop() async throws {
        let store = MemoryMeetingStore()
        let session = MeetingSession(store: store, capture: ScriptedMeetingCapture(events: [chunkEvent(.microphone)]), clock: ManualClock(start: MeetingFixtures.origin))
        let id = try await session.start(title: "Sync", sources: [.microphone])
        #expect(await store.isActiveLockHeld(id))
        #expect(try await store.loadDocument(id).transcriptState == .inProgress)

        let summary = try await session.stop()
        #expect(!(await store.isActiveLockHeld(id)))
        #expect(await store.lockAcquisitions == 1)
        #expect(await store.lockReleases == 1)
        // Released only after the final header (with endedAt) is stored.
        #expect(await store.headers[id]?.endedAt != nil)
        #expect(summary.header.endedAt != nil)
        #expect(summary.header.pendingFinalization == true)
        #expect(try await store.loadDocument(id).transcriptState == .none)
    }

    @Test func stopExpectingAnotherRecordingLeavesTheCurrentOneRunning() async throws {
        let store = MemoryMeetingStore()
        let session = MeetingSession(store: store, capture: ScriptedMeetingCapture(events: [chunkEvent(.microphone)]), clock: ManualClock(start: MeetingFixtures.origin))
        let current = try await session.start(title: "B", sources: [.microphone])
        await #expect(throws: MeetingSessionError.notRecording) {
            try await session.stop(expecting: MeetingID()) // a late stop meant for recording A
        }
        #expect(await session.currentMeeting == current)
        #expect(await store.isActiveLockHeld(current))
        let summary = try await session.stop(expecting: current)
        #expect(summary.header.id == current)
    }

    @Test func captureStartFailureReleasesLock() async throws {
        let store = MemoryMeetingStore()
        let session = MeetingSession(store: store, capture: ScriptedMeetingCapture(events: [], startError: .microphonePermissionDenied), clock: ManualClock(start: MeetingFixtures.origin))
        await #expect(throws: CaptureError.microphonePermissionDenied) {
            try await session.start(title: "Sync", sources: [.microphone])
        }
        let headers = await store.headers
        let id = try #require(headers.keys.first)
        #expect(!(await store.isActiveLockHeld(id)))
        #expect(await store.lockAcquisitions == 1)
        #expect(await store.lockReleases == 1)
        #expect(headers[id]?.endedAt != nil)
    }

    @Test func trackWriterFailureReleasesLock() async throws {
        let store = MemoryMeetingStore()
        await store.setTrackWriterError(StorageError.ioFailure("disk"))
        let session = MeetingSession(store: store, capture: ScriptedMeetingCapture(events: []), clock: ManualClock(start: MeetingFixtures.origin))
        await #expect(throws: StorageError.ioFailure("disk")) {
            try await session.start(title: "Sync", sources: [.microphone, .systemAudio])
        }
        let id = try #require(await store.headers.keys.first)
        #expect(!(await store.isActiveLockHeld(id)))
        #expect(await store.lockReleases == 1)
        // The session is reusable afterwards.
        await store.setTrackWriterError(nil)
        let next = try await session.start(title: "Retry", sources: [.microphone])
        #expect(await store.isActiveLockHeld(next))
        _ = try await session.stop()
        #expect(!(await store.isActiveLockHeld(next)))
    }

    @Test func automaticStopForSourceLossReleasesLock() async throws {
        let store = MemoryMeetingStore()
        let capture = ScriptedMeetingCapture(events: [SourcedCaptureEvent(source: .microphone, event: .failed(.noInputDevice))])
        let session = MeetingSession(store: store, capture: capture, clock: ManualClock(start: MeetingFixtures.origin))
        let id = try await session.start(title: "Sync", sources: [.microphone])
        try await waitUntil { await session.lastStopSummary != nil }
        try await waitUntil { !(await store.isActiveLockHeld(id)) }
        #expect(await store.lockReleases == 1)
    }
}

@Suite struct MeetingRecoveryTests {
    private let createdAt = Date(timeIntervalSince1970: 1_700_000_000)

    private func header(endedAt: Date? = nil, attempts: Int? = nil, sources: [CaptureSourceID] = [.microphone, .systemAudio]) -> MeetingHeader {
        MeetingHeader(title: "Crashed", createdAt: createdAt, origin: MeetingFixtures.origin, sources: sources, endedAt: endedAt, recoveryAttempts: attempts)
    }

    @Test func interruptedMeetingIsRecoverableAndPreparedFromTrackDuration() async throws {
        let store = MemoryMeetingStore()
        let interrupted = header()
        await store.seed(header: interrupted, tracks: [.microphone: Signals.silence(seconds: 10), .systemAudio: Signals.silence(seconds: 12)])
        let recovery = MeetingRecovery()
        let found = await recovery.recoverableMeetings(in: store)
        #expect(found.map(\.id) == [interrupted.id])

        let prepared = try await recovery.prepareForFinalize(interrupted, in: store, now: createdAt.addingTimeInterval(3_600))
        #expect(prepared.endedAt == createdAt.addingTimeInterval(12))
        #expect(prepared.recoveryAttempts == 1)
        #expect(await store.headers[interrupted.id] == prepared)
        // A crash after saving the header still leaves one attempt on the next launch.
        #expect(await recovery.recoverableMeetings(in: store).map(\.id) == [interrupted.id])
    }

    @Test func endedAtIsClampedToNow() async throws {
        let store = MemoryMeetingStore()
        let interrupted = header()
        await store.seed(header: interrupted, tracks: [.microphone: Signals.silence(seconds: 10)])
        let now = createdAt.addingTimeInterval(4)
        let prepared = try await MeetingRecovery().prepareForFinalize(interrupted, in: store, now: now)
        #expect(prepared.endedAt == now)
    }

    @Test func activelyLockedMeetingsAreSkipped() async throws {
        let store = MemoryMeetingStore()
        let active = header()
        await store.seed(header: active, tracks: [.microphone: Signals.silence(seconds: 5)])
        let lock = try #require(try await store.acquireActiveLock(active.id))
        #expect(await MeetingRecovery().recoverableMeetings(in: store).isEmpty)
        await lock.release()
        #expect(await MeetingRecovery().recoverableMeetings(in: store).map(\.id) == [active.id])
        #expect(await MeetingRecovery().recoverableMeetings(in: store, excluding: active.id).isEmpty)
    }

    @Test func attemptsAreBoundedAtTwo() async throws {
        let store = MemoryMeetingStore()
        let once = header(attempts: 1)
        let twice = header(attempts: 2)
        await store.seed(header: once, tracks: [.microphone: Signals.silence(seconds: 5)])
        await store.seed(header: twice, tracks: [.microphone: Signals.silence(seconds: 5)])
        #expect(MeetingRecovery.maxAttempts == 2)
        #expect(await MeetingRecovery().recoverableMeetings(in: store).map(\.id) == [once.id])

        // A finalize that keeps failing: each launch counts an attempt before finalizing.
        let prepared = try await MeetingRecovery().prepareForFinalize(once, in: store)
        #expect(prepared.recoveryAttempts == 2)
        #expect(await MeetingRecovery().recoverableMeetings(in: store).isEmpty)
    }

    @Test func stoppedUnpublishedMeetingIsRecoveredWithoutChangingItsEndTime() async throws {
        let store = MemoryMeetingStore()
        let empty = header()
        let missing = header()
        var ended = header(endedAt: createdAt.addingTimeInterval(60))
        let legacy = header(endedAt: createdAt.addingTimeInterval(60))
        var cancelled = header(endedAt: createdAt.addingTimeInterval(60))
        cancelled.pendingFinalization = false
        ended.pendingFinalization = true
        await store.seed(header: legacy, tracks: [.microphone: Signals.silence(seconds: 1)])
        await store.seed(header: cancelled, tracks: [.microphone: Signals.silence(seconds: 1)])
        await store.seed(header: empty, tracks: [.microphone: [], .systemAudio: []])
        await store.seed(header: missing, tracks: [:])
        await store.seed(header: ended, tracks: [.microphone: Signals.silence(seconds: 5)])
        let recovery = MeetingRecovery()
        #expect(await recovery.recoverableMeetings(in: store).map(\.id) == [ended.id])
        let prepared = try await recovery.prepareForFinalize(ended, in: store)
        #expect(prepared.endedAt == ended.endedAt)
        #expect(prepared.recoveryAttempts == 1)
        let second = try await recovery.prepareForFinalize(ended, in: store)
        #expect(second.recoveryAttempts == 2)
        #expect(await recovery.recoverableMeetings(in: store).isEmpty)
    }

    @Test func recoveredMeetingFinalizes() async throws {
        let store = MemoryMeetingStore()
        let interrupted = header(sources: [.microphone])
        await store.seed(header: interrupted, tracks: [.microphone: RollingFixtures.track(seconds: 5, words: MeetingFixtures.words)])
        let recovery = MeetingRecovery()
        for candidate in await recovery.recoverableMeetings(in: store) {
            _ = try await recovery.prepareForFinalize(candidate, in: store)
            let scheduler = FakeScheduler(asrResult: ASRResult(text: "", words: MeetingFixtures.words, meanConfidence: 0.9))
            let finalizer = MeetingFinalizer(scheduler: scheduler, store: store, asrModel: MeetingFixtures.asrModel, attribute: MeetingFixtures.splitAttributor)
            try await finalizer.finalize(candidate.id)
        }
        let document = try await store.loadDocument(interrupted.id)
        #expect(document.transcriptState == .final)
        #expect(document.derived?.segments.map(\.text) == ["Hello there.", "How are you?"])
        #expect(document.header.recoveryAttempts == 1)
        #expect(await recovery.recoverableMeetings(in: store).isEmpty)
        await #expect(throws: StorageError.self) {
            try await recovery.prepareForFinalize(interrupted, in: store)
        }
    }
}

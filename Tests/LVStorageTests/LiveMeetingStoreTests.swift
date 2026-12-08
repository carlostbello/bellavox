import Foundation
import LVCore
@testable import LVStorage
import Testing

/// A settled rolling segment on the microphone track.
func rollingSegment(_ id: String, _ start: Double, _ end: Double, _ text: String, source: CaptureSourceID = .microphone) -> TranscriptSegment {
    TranscriptSegment(id: id, source: source, attribution: .unknown(source), start: start, end: end, text: text,
                      words: [TimedWord(text: text, start: start, end: end, confidence: 0.8)])
}

func sampleRolling(revision: Int = 1, segments: [TranscriptSegment]? = nil, covered: Double = 4) -> RollingTranscript {
    RollingTranscript(sessionID: UUID(), revision: revision, updatedAt: wholeSecondNow(),
                      coveredSecondsBySource: [.microphone: covered], coveredSeconds: covered,
                      segments: segments ?? [rollingSegment("microphone-0", 0, 2, "Hello there."), rollingSegment("microphone-32000", 2, 4, "Second line.")])
}

@Suite("File meeting store: live rolling draft, lock and audio retention")
struct LiveMeetingStoreTests {
    static let origin = HostTime(nanos: 1_000_000_000)

    func makeMeeting(_ store: FileMeetingStore, createdAt: Date = wholeSecondNow(), endedAt: Date? = nil) async throws -> MeetingHeader {
        let header = MeetingHeader(title: "Live", createdAt: createdAt, origin: Self.origin, sources: [.microphone, .systemAudio], endedAt: endedAt)
        try await store.create(header)
        return header
    }

    func writeTrack(_ store: FileMeetingStore, _ id: MeetingID, source: CaptureSourceID = .microphone, frames: Int, close: Bool = true) async throws -> any TrackWriting {
        let writer = try await store.trackWriter(id, source: source, origin: Self.origin)
        try await writer.append(PCMChunk(samples: [Float](repeating: 0.25, count: frames), start: Self.origin))
        if close { _ = try await writer.close() }
        return writer
    }

    func entries(_ url: URL) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [])
    }

    // MARK: frame count

    @Test func trackFrameCountReadsHeaderOnly() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let header = try await makeMeeting(store)
        #expect(try await store.trackFrameCount(header.id, source: .microphone) == 0)

        // Open-ended (still recording) track: the count follows the file length.
        let writer = try await writeTrack(store, header.id, frames: 16_000, close: false)
        #expect(try await store.trackFrameCount(header.id, source: .microphone) == 16_000)
        try await writer.append(PCMChunk(samples: [Float](repeating: 0.1, count: 8_000), start: Self.origin.adding(seconds: 1)))
        #expect(try await store.trackFrameCount(header.id, source: .microphone) == 24_000)
        _ = try await writer.close()
        #expect(try await store.trackFrameCount(header.id, source: .microphone) == 24_000)
        #expect(try await store.trackFrameCount(header.id, source: .systemAudio) == 0)
    }

    @Test func trackFrameCountRejectsCorruptTrack() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let header = try await makeMeeting(store)
        try Data("not a caf".utf8).write(to: root.paths.trackFile(header.id, source: .microphone))
        let error = await thrownStorageErrorAsync { _ = try await store.trackFrameCount(header.id, source: .microphone) }
        #expect(error != nil)
    }

    // MARK: rolling draft

    @Test func saveAndLoadRollingIsAtomicAndIsolated() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let header = try await makeMeeting(store)
        #expect(try await store.loadRolling(header.id) == nil)

        _ = try await writeTrack(store, header.id, frames: 1_600)
        try await store.saveEdits(MeetingEdits(textOverrides: ["x": "y"]), for: header.id)
        let editsBefore = try Data(contentsOf: root.paths.editsFile(header.id))
        let trackBefore = try Data(contentsOf: root.paths.trackFile(header.id, source: .microphone))

        let first = sampleRolling(revision: 1)
        #expect(first.completeBySource == nil)
        try await store.saveRolling(first, for: header.id)
        #expect(try await store.loadRolling(header.id) == first)
        #expect(posixPermissions(root.paths.rollingFile(header.id)) == 0o600)

        var second = first
        second.revision = 2
        second.segments.append(rollingSegment("microphone-64000", 4, 6, "Third line."))
        second.coveredSeconds = 6
        second.coveredSecondsBySource[.microphone] = 6
        second.completeBySource = [.microphone: true, .systemAudio: false]
        try await store.saveRolling(second, for: header.id)
        #expect(try await store.loadRolling(header.id) == second)

        // Only rolling.json changed: no temp files left, tracks / derived / edits untouched.
        let dir = root.paths.meetingDirectory(header.id)
        #expect(entries(dir) == ["meeting.json", "tracks", "derived", "edits.json", "rolling.json"])
        #expect(entries(root.paths.derivedDirectory(header.id)).isEmpty)
        #expect(try Data(contentsOf: root.paths.editsFile(header.id)) == editsBefore)
        #expect(try Data(contentsOf: root.paths.trackFile(header.id, source: .microphone)) == trackBefore)
        #expect(try await store.loadDocument(header.id).derived == nil)

        let missing = await thrownStorageErrorAsync { try await store.saveRolling(first, for: MeetingID()) }
        #expect(missing == StorageError.notFound("meeting"))
    }

    @Test func corruptRollingNeverBlocksOpeningMeeting() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let header = try await makeMeeting(store)
        try Data("{\"schemaVersion\":1,\"payload\":{\"bogus\":true}}".utf8).write(to: root.paths.rollingFile(header.id))
        let doc = try await store.loadDocument(header.id)
        #expect(doc.rolling == nil)
        #expect(doc.header == header)
        #expect(await thrownStorageErrorAsync { _ = try await store.loadRolling(header.id) } != nil)

        try Data("{\"schemaVersion\":99,\"payload\":{}}".utf8).write(to: root.paths.rollingFile(header.id))
        #expect(try await store.loadDocument(header.id).rolling == nil)
        let newer = await thrownStorageErrorAsync { _ = try await store.loadRolling(header.id) }
        #expect(newer == StorageError.unsupportedSchema(found: 99, expected: 1))
    }

    // MARK: active lock

    @Test func activeLockAcquireContendAndRelease() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let other = FileMeetingStore(paths: root.paths)
        let header = try await makeMeeting(store)
        #expect(await store.isActiveLockHeld(header.id) == false)

        let handle = try #require(try await store.acquireActiveLock(header.id))
        #expect(posixPermissions(root.paths.activeLockFile(header.id)) == 0o600)
        #expect(await store.isActiveLockHeld(header.id))
        #expect(await other.isActiveLockHeld(header.id))

        // A second holder (separate open file description) is refused, from either store.
        let contended = await thrownStorageErrorAsync { _ = try await other.acquireActiveLock(header.id) }
        #expect(contended == StorageError.ioFailure("meeting lock held"))
        let again = await thrownStorageErrorAsync { _ = try await store.acquireActiveLock(header.id) }
        #expect(again == StorageError.ioFailure("meeting lock held"))
        // Probing never steals or breaks the lock.
        #expect(await store.isActiveLockHeld(header.id))

        await handle.release()
        #expect(await store.isActiveLockHeld(header.id) == false)
        await handle.release() // idempotent
        #expect((handle as? FileMeetingLockHandle)?.isReleased == true)

        let reacquired = try #require(try await other.acquireActiveLock(header.id))
        #expect(await store.isActiveLockHeld(header.id))
        await reacquired.release()
        #expect(await store.isActiveLockHeld(header.id) == false)

        let missing = await thrownStorageErrorAsync { _ = try await store.acquireActiveLock(MeetingID()) }
        #expect(missing == StorageError.notFound("meeting"))
        #expect(await store.isActiveLockHeld(MeetingID()) == false)
    }

    @Test func droppingLockHandleUnlocks() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let header = try await makeMeeting(store)
        var handle: (any MeetingLockHandle)? = try await store.acquireActiveLock(header.id)
        #expect(handle != nil)
        #expect(await store.isActiveLockHeld(header.id))
        handle = nil
        #expect(handle == nil)
        #expect(await store.isActiveLockHeld(header.id) == false)
    }

    // MARK: documents

    @Test func loadDocumentReportsLiveThenInterruptedThenFinal() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let header = try await makeMeeting(store)
        var doc = try await store.loadDocument(header.id)
        #expect(doc.rolling == nil)
        #expect(doc.isRecordingActive == false)
        #expect(doc.transcriptState == .interrupted)

        let lock = try #require(try await store.acquireActiveLock(header.id))
        doc = try await store.loadDocument(header.id)
        #expect(doc.isRecordingActive)
        #expect(doc.transcriptState == .inProgress)

        let rolling = sampleRolling(revision: 4)
        try await store.saveRolling(rolling, for: header.id)
        doc = try await store.loadDocument(header.id)
        #expect(doc.rolling == rolling)
        #expect(doc.transcriptState == .inProgress)
        let live = MeetingRecord(document: doc, segments: [])
        #expect(live.transcriptState == .inProgress)
        #expect(live.inProgress)
        #expect(live.isProvisional)
        #expect(live.generation == MeetingRecord.rollingGeneration(rolling.sessionID))
        #expect(live.revision == 4)
        #expect(live.coveredSeconds == rolling.coveredSeconds)

        // Crash / stop without finalize: unlocked, never ended.
        await lock.release()
        doc = try await store.loadDocument(header.id)
        #expect(doc.isRecordingActive == false)
        #expect(doc.transcriptState == .interrupted)
        #expect(MeetingRecord(document: doc, segments: []).transcriptState == .interrupted)

        // Finalized output wins over the leftover draft.
        var ended = header
        ended.endedAt = wholeSecondNow()
        try await store.updateHeader(ended)
        let final = sampleTranscript(text: "final")
        try await store.publishDerived(final, for: header.id)
        doc = try await store.loadDocument(header.id)
        #expect(doc.transcriptState == .final)
        #expect(doc.derived == final)
        let record = MeetingRecord(document: doc, segments: [.init(id: "microphone-0", start: 0, end: 1, speaker: "Speaker 1", source: "microphone", text: "final")])
        #expect(record.transcriptState == .final)
        #expect(!record.isProvisional)
        #expect(record.generation == MeetingRecord.finalGeneration(final.runID, segments: record.segments))
        #expect(record.generation.hasPrefix(MeetingRecord.finalGeneration(final.runID) + "-"))
        #expect(record.revision == 0)
        #expect(record.coveredSeconds == 1)
    }

    // MARK: retention

    @Test func purgeNeverDeletesActivelyRecordingMeeting() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let old = wholeSecondNow().addingTimeInterval(-400 * 86_400)
        let header = try await makeMeeting(store, createdAt: old)
        let lock = try #require(try await store.acquireActiveLock(header.id))
        try await store.purge(olderThan: wholeSecondNow())
        #expect(FileManager.default.fileExists(atPath: root.paths.meetingHeaderFile(header.id).path))
        await lock.release()
        try await store.purge(olderThan: wholeSecondNow())
        #expect(!FileManager.default.fileExists(atPath: root.paths.meetingDirectory(header.id).path))
    }

    @Test func purgeAudioTracksRemovesOnlyFinalizedOldAudio() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let now = wholeSecondNow()
        let old = now.addingTimeInterval(-30 * 86_400)
        let cutoff = now.addingTimeInterval(-7 * 86_400)

        func finalizedMeeting(endedAt: Date) async throws -> MeetingHeader {
            let header = try await makeMeeting(store, createdAt: endedAt.addingTimeInterval(-3600), endedAt: endedAt)
            _ = try await writeTrack(store, header.id, source: .microphone, frames: 1_600)
            _ = try await writeTrack(store, header.id, source: .systemAudio, frames: 1_600)
            try await store.publishDerived(sampleTranscript(), for: header.id)
            return header
        }

        let expired = try await finalizedMeeting(endedAt: old)
        let edits = MeetingEdits(textOverrides: ["microphone-0": "edited"])
        try await store.saveEdits(edits, for: expired.id)
        try await store.saveRolling(sampleRolling(), for: expired.id)
        let expiredDerived = try await store.loadDocument(expired.id).derived

        let recent = try await finalizedMeeting(endedAt: now.addingTimeInterval(-86_400))
        let lockedOld = try await finalizedMeeting(endedAt: old)
        let lock = try #require(try await store.acquireActiveLock(lockedOld.id))

        // Ended long ago but never finalized (no `current`): audio is the only copy of the speech.
        let unfinalized = try await makeMeeting(store, createdAt: old, endedAt: old)
        _ = try await writeTrack(store, unfinalized.id, frames: 1_600)
        let missingFinal = try await finalizedMeeting(endedAt: old)
        let missingRun = try #require(await store.currentRunID(missingFinal.id))
        let transcript = root.paths.derivedRunDirectory(missingFinal.id, runID: missingRun).appendingPathComponent("transcript.json")
        try FileManager.default.removeItem(at: transcript)
        // Never ended (interrupted / still recording without a lock): kept for recovery.
        let neverEnded = try await makeMeeting(store, createdAt: old)
        _ = try await writeTrack(store, neverEnded.id, frames: 1_600)
        try await store.publishDerived(sampleTranscript(), for: neverEnded.id)

        try await store.purgeAudioTracks(olderThan: cutoff)

        #expect(entries(root.paths.tracksDirectory(expired.id)).isEmpty)
        let doc = try await store.loadDocument(expired.id)
        #expect(doc.trackURLs.isEmpty)
        #expect(doc.header == expired)
        #expect(doc.derived == expiredDerived)
        #expect(doc.edits == edits)
        #expect(doc.rolling != nil)

        #expect(entries(root.paths.tracksDirectory(recent.id)) == ["microphone.caf", "systemAudio.caf"])
        #expect(entries(root.paths.tracksDirectory(lockedOld.id)) == ["microphone.caf", "systemAudio.caf"])
        #expect(entries(root.paths.tracksDirectory(unfinalized.id)) == ["microphone.caf"])
        let recoverable = try await store.loadDocument(missingFinal.id)
        #expect(recoverable.derived == nil)
        #expect(recoverable.trackURLs.count == 2)
        #expect(entries(root.paths.tracksDirectory(neverEnded.id)) == ["microphone.caf"])

        await lock.release()
        try await store.purgeAudioTracks(olderThan: cutoff)
        #expect(entries(root.paths.tracksDirectory(lockedOld.id)).isEmpty)
        #expect(entries(root.paths.tracksDirectory(recent.id)).count == 2)
        // Idempotent.
        try await store.purgeAudioTracks(olderThan: cutoff)
    }

    @Test func retentionManagerAppliesSeparateAudioRetention() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let exportFolder = root.url.deletingLastPathComponent().appendingPathComponent("lv-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: exportFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportFolder) }
        let exported = exportFolder.appendingPathComponent("2026-11-01 Old meeting.md")
        try Data("# Old meeting\n".utf8).write(to: exported)

        let store = FileMeetingStore(paths: root.paths)
        let now = wholeSecondNow()
        let ended = now.addingTimeInterval(-10 * 86_400)
        let header = try await makeMeeting(store, createdAt: ended.addingTimeInterval(-600), endedAt: ended)
        _ = try await writeTrack(store, header.id, frames: 1_600)
        try await store.publishDerived(sampleTranscript(), for: header.id)

        let manager = RetentionManager(paths: root.paths, meetings: store)
        // Disabled (0): audio kept.
        try await manager.apply(AppSettings(meetingRetentionDays: 90, meetingAudioRetentionDays: 0), now: now)
        #expect(entries(root.paths.tracksDirectory(header.id)) == ["microphone.caf"])
        // Longer than the meeting's age: kept.
        try await manager.apply(AppSettings(meetingRetentionDays: 90, meetingAudioRetentionDays: 30), now: now)
        #expect(entries(root.paths.tracksDirectory(header.id)) == ["microphone.caf"])

        let settings = AppSettings(meetingRetentionDays: 90, autoExportMarkdown: true, autoExportFolderPath: exportFolder.path, meetingAudioRetentionDays: 7)
        try await manager.apply(settings, now: now)
        #expect(entries(root.paths.tracksDirectory(header.id)).isEmpty)
        let doc = try await store.loadDocument(header.id)
        #expect(doc.derived != nil)
        #expect(try await store.list().map(\.id) == [header.id])
        // The opt-in export folder lives outside retention.
        #expect(try String(contentsOf: exported, encoding: .utf8) == "# Old meeting\n")

        // Full meeting retention still deletes the whole meeting.
        try await manager.apply(AppSettings(meetingRetentionDays: 5, meetingAudioRetentionDays: 7), now: now)
        #expect(try await store.list().isEmpty)
        #expect(FileManager.default.fileExists(atPath: exported.path))
    }
}

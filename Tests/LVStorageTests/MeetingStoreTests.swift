import Foundation
import LVCore
@testable import LVStorage
import Testing

@Suite("File meeting store")
struct MeetingStoreTests {
    func makeMeeting(_ store: FileMeetingStore, createdAt: Date = wholeSecondNow(), endedAt: Date? = nil) async throws -> MeetingHeader {
        let header = MeetingHeader(title: "Weekly", createdAt: createdAt, origin: HostTime(nanos: 1_000_000_000),
                                   sources: [.microphone, .systemAudio], endedAt: endedAt)
        try await store.create(header)
        return header
    }

    @Test func createLoadAndUpdateHeader() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        var header = try await makeMeeting(store)
        var doc = try await store.loadDocument(header.id)
        #expect(doc.header == header)
        #expect(doc.derived == nil)
        #expect(doc.edits == MeetingEdits())

        header.gaps = [.systemAudio: [TimelineGap(start: HostTime(nanos: 2_000_000_000), end: HostTime(nanos: 3_000_000_000), reason: .sleep)]]
        header.endedAt = wholeSecondNow()
        try await store.updateHeader(header)
        doc = try await store.loadDocument(header.id)
        #expect(doc.header == header)
        #expect(posixPermissions(root.paths.meetingDirectory(header.id)) == 0o700)
        #expect(posixPermissions(root.paths.meetingHeaderFile(header.id)) == 0o600)

        let err = await thrownStorageErrorAsync { try await store.create(header) }
        #expect(err == StorageError.ioFailure("meeting already exists"))
    }

    @Test func publishSwitchesCurrentAndPrunesOldRuns() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let header = try await makeMeeting(store)

        let first = sampleTranscript(text: "first")
        try await store.publishDerived(first, for: header.id)
        #expect(try await store.loadDocument(header.id).derived == first)

        let second = sampleTranscript(text: "second")
        try await store.publishDerived(second, for: header.id)
        #expect(try await store.loadDocument(header.id).derived == second)

        let third = sampleTranscript(text: "third")
        try await store.publishDerived(third, for: header.id)
        let runs = try FileManager.default.contentsOfDirectory(atPath: root.paths.derivedDirectory(header.id).path)
        #expect(Set(runs) == Set([second.runID.uuidString, third.runID.uuidString]))
        let pointer = try String(contentsOf: root.paths.currentPointerFile(header.id), encoding: .utf8)
        #expect(pointer == third.runID.uuidString)
    }

    @Test func cancelledPublishLeavesPreviousCurrentIntact() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let header = try await makeMeeting(store)
        let first = sampleTranscript(text: "first")
        try await store.publishDerived(first, for: header.id)

        let second = sampleTranscript(text: "second")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await store.publishDerived(second, for: header.id)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await store.loadDocument(header.id).derived == first)
        // The cancelled run directory was removed.
        let runs = try FileManager.default.contentsOfDirectory(atPath: root.paths.derivedDirectory(header.id).path)
        #expect(runs == [first.runID.uuidString])
    }

    @Test func restoreUsesPublishedPredecessorAndInvalidatesTheCursorGeneration() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let header = try await makeMeeting(store, endedAt: wholeSecondNow())
        let first = sampleTranscript(text: "first")
        let second = sampleTranscript(text: "second")
        try await store.publishDerived(first, for: header.id)
        // A run left behind before its pointer switch cannot be restored.
        let orphan = sampleTranscript(text: "unpublished")
        let orphanFile = root.paths.derivedRunDirectory(header.id, runID: orphan.runID).appendingPathComponent("transcript.json")
        try AtomicFile.writeVersioned(orphan, schemaVersion: DerivedTranscript.schemaVersion, to: orphanFile)
        #expect(await store.previousTranscriptRunID(header.id, current: first.runID) == nil)
        try await store.publishDerived(second, for: header.id)
        let edits = MeetingEdits(textOverrides: ["microphone-0": "edited"], deletedSegments: ["microphone-1"])
        try await store.saveEdits(edits, for: header.id)
        let reopened = FileMeetingStore(paths: root.paths)
        let lock = try #require(try await store.acquireActiveLock(header.id))
        await #expect(throws: StorageError.self) {
            try await reopened.restorePreviousTranscript(header.id, current: second.runID)
        }
        await lock.release()
        #expect(try await reopened.restorePreviousTranscript(header.id, current: second.runID))
        #expect(try await reopened.restorePreviousTranscript(header.id, current: second.runID) == false)
        let document = try await reopened.loadDocument(header.id)
        let restored = try #require(document.derived)
        #expect(restored.runID != first.runID && restored.runID != second.runID)
        #expect(restored.segments == first.segments)
        #expect(document.edits == edits)
        #expect(await reopened.previousTranscriptRunID(header.id, current: restored.runID) == second.runID)
    }

    @Test func retentionKeepsUnpublishedAudioAfterRecoveryAttemptsAreExhausted() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let now = wholeSecondNow()
        var header = try await makeMeeting(store, createdAt: now.addingTimeInterval(-100_000), endedAt: now.addingTimeInterval(-90_000))
        header.recoveryAttempts = 2
        header.pendingFinalization = true
        try await store.updateHeader(header)
        let writer = try await store.trackWriter(header.id, source: .microphone, origin: header.origin)
        try await writer.append(PCMChunk(samples: [Float](repeating: 0.2, count: 1_600), start: header.origin))
        _ = try await writer.close()
        try await store.purgeAudioTracks(olderThan: now)
        try await store.purge(olderThan: now)
        #expect(try await store.trackFrameCount(header.id, source: .microphone) == 1_600)
        try await store.publishDerived(sampleTranscript(), for: header.id)
        try await store.purge(olderThan: now)
        #expect(try await store.list().isEmpty)
    }

    @Test func publishNeverTouchesTracksOrEdits() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let header = try await makeMeeting(store)

        let writer = try await store.trackWriter(header.id, source: .microphone, origin: header.origin)
        try await writer.append(PCMChunk(samples: [Float](repeating: 0.2, count: 3_200), start: header.origin))
        _ = try await writer.close()

        var edits = MeetingEdits()
        edits.textOverrides["microphone-0"] = "edited"
        edits.speakerNames[SpeakerKey(source: .microphone, slot: 0)] = "Alex"
        try await store.saveEdits(edits, for: header.id)

        let trackURL = root.paths.trackFile(header.id, source: .microphone)
        let trackBefore = try Data(contentsOf: trackURL)
        let editsBefore = try Data(contentsOf: root.paths.editsFile(header.id))
        let editsModified = try FileManager.default.attributesOfItem(atPath: root.paths.editsFile(header.id).path)[.modificationDate] as? Date

        try await store.publishDerived(sampleTranscript(text: "one"), for: header.id)
        try await store.publishDerived(sampleTranscript(text: "two"), for: header.id)

        #expect(try Data(contentsOf: trackURL) == trackBefore)
        #expect(try Data(contentsOf: root.paths.editsFile(header.id)) == editsBefore)
        #expect(try FileManager.default.attributesOfItem(atPath: root.paths.editsFile(header.id).path)[.modificationDate] as? Date == editsModified)

        let doc = try await store.loadDocument(header.id)
        #expect(doc.edits == edits)
        #expect(doc.trackURLs[.microphone] != nil)
        #expect(doc.trackURLs[.systemAudio] == nil)
        #expect(try await store.readTrack(header.id, source: .microphone).count == 3_200)
    }

    @Test func invalidCurrentPointerIsIgnored() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let header = try await makeMeeting(store)
        try AtomicFile.write(Data("../../../etc".utf8), to: root.paths.currentPointerFile(header.id))
        #expect(try await store.loadDocument(header.id).derived == nil)
    }

    @Test func listDeleteAndPurge() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let now = wholeSecondNow()
        let old = try await makeMeeting(store, createdAt: now.addingTimeInterval(-100 * 86_400), endedAt: now.addingTimeInterval(-100 * 86_400))
        let recent = try await makeMeeting(store, createdAt: now.addingTimeInterval(-86_400))
        #expect(try await store.list().map(\.id) == [recent.id, old.id])

        try await store.purge(olderThan: now.addingTimeInterval(-90 * 86_400))
        #expect(try await store.list().map(\.id) == [recent.id])
        #expect(!FileManager.default.fileExists(atPath: root.paths.meetingDirectory(old.id).path))

        try await store.delete(recent.id)
        try await store.delete(recent.id) // idempotent
        #expect(try await store.list().isEmpty)
    }

    @Test func newerSchemaMeetingIsSkippedInListAndErrorsOnLoad() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let header = try await makeMeeting(store)
        try AtomicFile.write(Data("{\"schemaVersion\": 9, \"payload\": {}}".utf8), to: root.paths.meetingHeaderFile(header.id))
        #expect(try await store.list().isEmpty)
        let err = await thrownStorageErrorAsync { _ = try await store.loadDocument(header.id) }
        #expect(err == StorageError.unsupportedSchema(found: 9, expected: 1))
    }
}

@Suite("Retention")
struct RetentionTests {
    @Test func purgesByAgeAndRespectsDisabled() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let history = JSONHistoryStore(paths: root.paths)
        let meetings = FileMeetingStore(paths: root.paths)
        let now = Date()
        let oldEntry = DictationEntry(createdAt: now.addingTimeInterval(-40 * 86_400), rawText: "a", finalText: "a", cleanupApplied: false, outcome: "pasted", durationSeconds: 1)
        let newEntry = DictationEntry(createdAt: now.addingTimeInterval(-1 * 86_400), rawText: "b", finalText: "b", cleanupApplied: false, outcome: "pasted", durationSeconds: 1)
        try await history.append(oldEntry)
        try await history.append(newEntry)
        let oldMeeting = MeetingHeader(title: "old", createdAt: now.addingTimeInterval(-120 * 86_400), origin: HostTime(nanos: 0), sources: [.microphone])
        try await meetings.create(oldMeeting)

        let manager = RetentionManager(paths: root.paths, history: history, meetings: meetings)
        var settings = AppSettings(historyRetentionDays: 30, meetingRetentionDays: 0)
        try await manager.apply(settings, now: now)
        #expect(try await history.recent(limit: 10).map(\.id) == [newEntry.id])
        #expect(try await meetings.list().count == 1) // meeting purging disabled

        settings.meetingRetentionDays = 90
        try await RetentionManager(paths: root.paths).apply(settings, now: now)
        #expect(try await meetings.list().isEmpty)
    }

    @Test func cutoffMath() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(RetentionManager.cutoff(days: 0, now: now) == nil)
        #expect(RetentionManager.cutoff(days: -3, now: now) == nil)
        #expect(RetentionManager.cutoff(days: 2, now: now) == Date(timeIntervalSince1970: 1_000_000 - 172_800))
    }
}

@Suite("Legacy meeting sidecars")
struct LegacySidecarTests {
    private struct Envelope<T: Encodable>: Encodable {
        let schemaVersion: Int
        let payload: T
    }

    private struct OldChapter: Encodable {
        let title: String
        let start: Double
        let end: Double?
    }

    private func write<T: Encodable>(_ payload: T, to url: URL) throws {
        try JSONEncoder().encode(Envelope(schemaVersion: 1, payload: payload)).write(to: url)
    }

    @Test func legacyNotesAndChaptersFillMissingHeaderFields() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let created = wholeSecondNow()
        let header = MeetingHeader(title: "Weekly", createdAt: created, origin: HostTime(nanos: 1), sources: [.microphone],
                                   endedAt: created.addingTimeInterval(600))
        try await store.create(header)
        let dir = root.paths.meetingDirectory(header.id)
        try Data("# Ship plan\n\nDecided to ship Friday.\nAna owns QA.\n".utf8).write(to: dir.appendingPathComponent("notes.md"))
        try write([OldChapter(title: "Hiring", start: 240, end: nil), OldChapter(title: "Intro", start: 0, end: nil)],
                  to: dir.appendingPathComponent("chapters.json"))

        let loaded = try await store.loadDocument(header.id).header
        #expect(loaded.notes?.title == "Ship plan")
        #expect(loaded.notes?.summary == "Decided to ship Friday.\nAna owns QA.")
        #expect(loaded.notes?.isProvisional == false)
        #expect(loaded.chapters?.map(\.title) == ["Intro", "Hiring"])
        #expect(loaded.chapters?.map(\.endSeconds) == [240, 600])
        #expect(loaded.chapters?.first?.id == MeetingChapter.stableID(startSeconds: 0))
        // Listing sees the same fallback.
        #expect(try await store.list().first?.notes?.title == "Ship plan")
    }

    @Test func populatedHeaderFieldsWinOverSidecars() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let notes = MeetingNotes(title: "Header notes", summary: "From the header.", generatedAt: wholeSecondNow(), isProvisional: false)
        let chapters = [MeetingChapter(id: "chapter-0", title: "Header chapter", startSeconds: 0, endSeconds: 60)]
        let header = MeetingHeader(title: "Weekly", origin: HostTime(nanos: 1), sources: [.microphone], notes: notes, chapters: chapters)
        try await store.create(header)
        let dir = root.paths.meetingDirectory(header.id)
        try Data("Legacy notes".utf8).write(to: dir.appendingPathComponent("notes.md"))
        try write([OldChapter(title: "Legacy", start: 0, end: 30)], to: dir.appendingPathComponent("chapters.json"))

        let loaded = try await store.loadDocument(header.id).header
        #expect(loaded.notes == notes)
        #expect(loaded.chapters == chapters)
    }

    /// Astra P1 #3: clearing notes/chapters (after the user deleted transcript text) must stick.
    /// Saving any header folds the sidecars in and deletes them, so they can never resurrect.
    @Test func clearingNotesAndChaptersDeletesLegacySidecarsSoTheyNeverResurrect() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let header = MeetingHeader(title: "Weekly", origin: HostTime(nanos: 1), sources: [.microphone])
        try await store.create(header)
        let dir = root.paths.meetingDirectory(header.id)
        let notesFile = dir.appendingPathComponent("notes.md")
        let chaptersFile = dir.appendingPathComponent("chapters.json")
        try Data("# Secret plan\n\nThe deleted sentence.".utf8).write(to: notesFile)
        try write([OldChapter(title: "Deleted topic", start: 0, end: 30)], to: chaptersFile)

        var loaded = try await store.loadDocument(header.id).header
        #expect(loaded.notes?.title == "Secret plan")
        #expect(loaded.chapters?.map(\.title) == ["Deleted topic"])

        loaded.notes = nil
        loaded.chapters = nil
        try await store.updateHeader(loaded)
        #expect(!FileManager.default.fileExists(atPath: notesFile.path))
        #expect(!FileManager.default.fileExists(atPath: chaptersFile.path))

        let reloaded = try await store.loadDocument(header.id).header
        #expect(reloaded.notes == nil)
        #expect(reloaded.chapters == nil)
        #expect(try await store.list().first?.notes == nil)
    }

    @Test func savingAnUnrelatedChangeMigratesSidecarsIntoTheHeader() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let header = MeetingHeader(title: "Weekly", origin: HostTime(nanos: 1), sources: [.microphone])
        try await store.create(header)
        let dir = root.paths.meetingDirectory(header.id)
        try Data("Legacy notes".utf8).write(to: dir.appendingPathComponent("notes.md"))
        try write([OldChapter(title: "Legacy", start: 0, end: 30)], to: dir.appendingPathComponent("chapters.json"))

        var loaded = try await store.loadDocument(header.id).header
        loaded.title = "Renamed"
        try await store.updateHeader(loaded)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("notes.md").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("chapters.json").path))

        let reloaded = try await store.loadDocument(header.id).header
        #expect(reloaded.title == "Renamed")
        #expect(reloaded.notes?.summary == "Legacy notes")
        #expect(reloaded.chapters?.map(\.title) == ["Legacy"])
    }

    @Test func plainOrBlankOrCorruptSidecarsDegradeQuietly() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let header = MeetingHeader(title: "Weekly", origin: HostTime(nanos: 1), sources: [.microphone])
        try await store.create(header)
        let dir = root.paths.meetingDirectory(header.id)
        try Data("Just some notes.".utf8).write(to: dir.appendingPathComponent("notes.md"))
        try Data("not json".utf8).write(to: dir.appendingPathComponent("chapters.json"))
        var loaded = try await store.loadDocument(header.id).header
        #expect(loaded.notes?.title == "Weekly")
        #expect(loaded.notes?.summary == "Just some notes.")
        #expect(loaded.chapters == nil)

        try Data("  \n".utf8).write(to: dir.appendingPathComponent("notes.md"))
        loaded = try await store.loadDocument(header.id).header
        #expect(loaded.notes == nil)
    }
}

import Foundation
import LVCore
@testable import LVStorage
import LVTestSupport
import Testing

@Suite("History statistics and batch delete")
struct HistoryStatsTests {
    typealias F = SearchFixtures

    func entry(_ iso: String, _ text: String, seconds: Double = 2, app: String? = nil) -> DictationEntry {
        DictationEntry(createdAt: F.date(iso), rawText: text, finalText: text, cleanupApplied: false, outcome: "pasted",
                       durationSeconds: seconds, targetBundleID: app)
    }

    @Test func emptyHistoryHasZeroStats() {
        #expect(HistoryStats.compute([], now: F.fixtureNow, calendar: F.utc) == HistoryStats())
    }

    @Test func totalsAveragesAndPerAppCounts() {
        let entries = [
            entry("2026-12-01T09:00:00Z", "hello world", seconds: 6, app: "com.apple.mail"),          // 2 words, 11 chars
            entry("2026-12-01T10:00:00Z", "ship it — today!", seconds: 3, app: "com.apple.mail"),     // 3 words ("—" is not a word)
            entry("2026-11-30T10:00:00Z", "one two three four five", seconds: 3, app: "com.tinyspeck.slackmacgap"),
            entry("2026-11-29T10:00:00Z", "café", seconds: 0, app: nil),                              // no speaking time recorded
        ]
        let stats = HistoryStats.compute(entries, now: F.fixtureNow, calendar: F.utc)
        #expect(stats.totalDictations == 4)
        #expect(stats.totalWords == 2 + 3 + 5 + 1)
        #expect(stats.totalCharacters == 11 + 16 + 23 + 4)
        #expect(stats.totalSpeakingSeconds == 12)
        #expect(abs(stats.averageWordsPerMinute - Double(11) / (12.0 / 60)) < 1e-9)
        #expect(stats.perApp == ["com.apple.mail": 2, "com.tinyspeck.slackmacgap": 1, HistoryStats.unknownApp: 1])
        #expect(stats.topApps.first?.bundleID == "com.apple.mail")
        #expect(stats.firstDictationAt == F.date("2026-11-29T10:00:00Z"))
        #expect(stats.lastDictationAt == F.date("2026-12-01T10:00:00Z"))
    }

    @Test func dailyActivityUsesLocalCalendarAndEstimatesSavingsFromTimedWords() throws {
        var local = F.utc
        local.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let entries = [
            entry("2026-12-02T08:00:00Z", "three more words", seconds: 1, app: "com.example.b"),
            entry("2026-12-02T07:59:00Z", "two words", seconds: 1, app: "com.example.a"),
            entry("2026-12-01T08:00:00Z", "no recording duration", seconds: 0),
        ]
        let stats = HistoryStats.compute(entries, now: F.fixtureNow, calendar: local)
        #expect(stats.daily.map(\.date) == [F.date("2026-12-01T08:00:00Z"), F.date("2026-12-02T08:00:00Z")])
        #expect(stats.daily.map(\.dictations) == [2, 1])
        #expect(stats.daily.map(\.words) == [5, 3])
        #expect(stats.daily.map(\.speakingSeconds) == [1, 1])
        #expect(stats.topApps.map(\.bundleID) == ["com.example.a", "com.example.b", HistoryStats.unknownApp])
        #expect(stats.estimatedSecondsSaved() == 5.5)
        #expect(stats.estimatedSecondsSaved(typingWordsPerMinute: 60) == 3)
        #expect(stats.estimatedSecondsSaved(typingWordsPerMinute: 200) == 0)
        #expect(stats.estimatedSecondsSaved(typingWordsPerMinute: .infinity) == 0)

        let data = try JSONEncoder().encode(stats)
        #expect(try JSONDecoder().decode(HistoryStats.self, from: data) == stats)
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "daily")
        legacy.removeValue(forKey: "timedWords")
        let decoded = try JSONDecoder().decode(HistoryStats.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(decoded.totalDictations == 3)
        #expect(decoded.daily.isEmpty)
        #expect(decoded.estimatedSecondsSaved() == 0)
    }

    @Test func activeDaysAndStreaks() {
        let entries = [
            entry("2026-11-20T10:00:00Z", "a"), entry("2026-11-21T10:00:00Z", "b"), entry("2026-11-22T10:00:00Z", "c"),
            entry("2026-11-23T10:00:00Z", "d"),
            entry("2026-11-29T10:00:00Z", "e"), entry("2026-11-30T23:59:00Z", "f"), entry("2026-12-01T00:01:00Z", "g"),
            entry("2026-12-01T08:00:00Z", "h"),
        ]
        let stats = HistoryStats.compute(entries, now: F.fixtureNow, calendar: F.utc)
        #expect(stats.activeDays == 7)
        #expect(stats.currentStreakDays == 3)
        #expect(stats.longestStreakDays == 4)
    }

    @Test func streakSurvivesUntilTheEndOfTodayAndBreaksAfterAGap() {
        let yesterdayOnly = [entry("2026-11-29T10:00:00Z", "a"), entry("2026-11-30T10:00:00Z", "b")]
        #expect(HistoryStats.compute(yesterdayOnly, now: F.fixtureNow, calendar: F.utc).currentStreakDays == 2)
        let stale = [entry("2026-11-27T10:00:00Z", "a"), entry("2026-11-28T10:00:00Z", "b")]
        let stats = HistoryStats.compute(stale, now: F.fixtureNow, calendar: F.utc)
        #expect(stats.currentStreakDays == 0)
        #expect(stats.longestStreakDays == 2)
    }

    @Test func jsonStoreStatsAndBatchDelete() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = JSONHistoryStore(paths: root.paths)
        let entries = (0..<5).map { i in entry("2026-11-2\(i + 1)T10:00:00Z", "word \(i)", app: i.isMultiple(of: 2) ? "com.example.even" : nil) }
        for e in entries { try await store.append(e) }

        let stats = try await store.stats(now: F.fixtureNow, calendar: F.utc)
        #expect(stats.totalDictations == 5)
        #expect(stats.totalWords == 10)
        #expect(stats.perApp == ["com.example.even": 3, HistoryStats.unknownApp: 2])

        try await store.delete(ids: [entries[1].id, entries[3].id, UUID()])
        #expect(try await store.all().map(\.id) == [entries[0].id, entries[2].id, entries[4].id])

        // Empty and unknown-only sets are no-ops.
        try await store.delete(ids: [])
        try await store.delete(ids: [UUID()])
        #expect(try await store.all().count == 3)

        // Through the protocol, the store's own implementation is used.
        let protocolStore: any HistoryStoring = store
        try await protocolStore.delete(ids: [entries[0].id, entries[4].id])
        #expect(try await store.all().map(\.id) == [entries[2].id])
    }

    @Test func batchDeleteOnMissingFileCreatesNothing() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = JSONHistoryStore(paths: root.paths)
        try await store.delete(ids: [UUID()])
        #expect(!FileManager.default.fileExists(atPath: root.paths.historyFile.path))
    }

    @Test func batchDeleteDefaultImplementation() async throws {
        let store = MemoryHistoryStore()
        let a = entry("2026-11-28T10:00:00Z", "a"), b = entry("2026-11-29T10:00:00Z", "b"), c = entry("2026-11-30T10:00:00Z", "c")
        for e in [a, b, c] { try await store.append(e) }
        let protocolStore: any HistoryStoring = store
        try await protocolStore.delete(ids: [a.id, c.id])
        #expect(await store.entries.map(\.id) == [b.id])
    }

    @Test func dictationEntryDecodesWithoutTargetBundleID() throws {
        let legacy = """
        {"id":"\(UUID().uuidString)","createdAt":786189600,"rawText":"a","finalText":"a","cleanupApplied":false,"outcome":"pasted","durationSeconds":1}
        """
        let decoded = try AtomicFile.makeDecoder().decode(DictationEntry.self, from: Data(legacy.utf8))
        #expect(decoded.targetBundleID == nil)

        let withApp = entry("2026-11-30T10:00:00Z", "a", app: "com.apple.notes")
        let roundTripped = try AtomicFile.makeDecoder().decode(DictationEntry.self, from: AtomicFile.makeEncoder().encode(withApp))
        #expect(roundTripped == withApp)
    }
}

@Suite("Meeting intelligence lives on the header")
struct MeetingHeaderIntelligenceTests {
    @Test func notesAndChaptersRoundTripThroughHeader() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        var header = MeetingHeader(title: "Sync", createdAt: wholeSecondNow(), origin: HostTime(nanos: 1), sources: [.microphone])
        try await store.create(header)
        #expect(try await store.loadDocument(header.id).header.notes == nil)

        header.notes = MeetingNotes(title: "Ship plan", summary: "Decided to ship Friday.", generatedAt: wholeSecondNow(), isProvisional: false)
        header.chapters = [
            MeetingChapter(id: MeetingChapter.stableID(startSeconds: 60), title: "B", startSeconds: 60, endSeconds: 120),
            MeetingChapter(id: MeetingChapter.stableID(startSeconds: 0), title: "A", startSeconds: 0, endSeconds: 60, summary: "intro"),
        ]
        try await store.updateHeader(header)

        let loaded = try await store.loadDocument(header.id).header
        #expect(loaded.notes == header.notes)
        let record = MeetingRecord(header: loaded)
        #expect(record.notesText == "Decided to ship Friday.")
        #expect(record.chapters.map(\.title) == ["A", "B"])
        // No sidecar files: the header is the single source of truth.
        let files = try FileManager.default.contentsOfDirectory(atPath: root.paths.meetingDirectory(header.id).path)
        #expect(!files.contains("notes.md"))
        #expect(!files.contains("chapters.json"))
    }

    @Test func provisionalTitleOnlyNotesAreNotIndexedAsNotes() {
        let header = MeetingHeader(title: "Sync", origin: HostTime(nanos: 1), sources: [.microphone],
                                   notes: MeetingNotes(title: "Sync", summary: "  ", isProvisional: true))
        let record = MeetingRecord(header: header)
        #expect(record.notesText == nil)
        let index = TranscriptSearchIndex(meetings: [record])
        #expect(index.documents.allSatisfy { $0.kind != .notes })
    }
}

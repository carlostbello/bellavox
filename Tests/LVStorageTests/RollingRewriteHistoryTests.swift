import Foundation
import LVCore
import LVTestSupport
@testable import LVStorage
import Testing

/// Rewrite history: every rewrite after a reader's revision is considered, persisted with the
/// draft, and readers fall back to a conservative reset when the history can't prove safety.
@Suite("Rolling rewrite history")
struct RollingRewriteHistoryTests {
    typealias R = TranscriptCursorRegressionTests

    static func live(_ segments: [MeetingRecord.Segment], revision: Int, history: [RollingRewrite]?, base: Int?) -> MeetingRecord {
        let last = history?.last
        return MeetingRecord(id: R.meetingID, title: "Synthetic", createdAt: R.created, segments: segments, inProgress: true,
                             coveredSeconds: segments.map(\.end).max(), generation: MeetingRecord.rollingGeneration(R.session),
                             revision: revision, lastRewriteRevision: last?.revision ?? 0, lastRewriteFromSeconds: last?.fromSeconds,
                             rewriteHistory: history, rewriteHistoryBaseRevision: base)
    }

    func cursorAtRevisionTenThrough100s() throws -> (segments: [MeetingRecord.Segment], cursor: String) {
        let read = try R.follow(Self.live(R.tenth, revision: 10, history: [], base: 0), held: [], cursor: nil)
        #expect(read.segments.last?.end == 99.5)
        return (read.segments, read.cursor)
    }

    @Test func rewriteAt10sThen110sResetsAReaderAt100s() throws {
        let read = try cursorAtRevisionTenThrough100s()
        var revised = R.tenth
        revised.remove(at: 1)
        revised.append(R.seg(11, 110, 119.5))
        let history = [RollingRewrite(revision: 11, fromSeconds: 10), RollingRewrite(revision: 12, fromSeconds: 110)]
        let next = try R.slice(Self.live(revised, revision: 12, history: history, base: 0), cursor: read.cursor)
        #expect(next.cursorReset && next.cursorResetReason == "rolling_revised")
        #expect(next.segments == revised)
    }

    @Test func aRewriteOnlyBeyondTheReaderStaysAPlainDelta() throws {
        let read = try cursorAtRevisionTenThrough100s()
        let extended = R.tenth + [R.seg(11, 110, 119.5)]
        let history = [RollingRewrite(revision: 4, fromSeconds: 5), RollingRewrite(revision: 12, fromSeconds: 110)]
        let next = try R.slice(Self.live(extended, revision: 12, history: history, base: 0), cursor: read.cursor)
        #expect(!next.cursorReset)
        #expect(next.segments == [R.seg(11, 110, 119.5)])
    }

    @Test func prunedHistoryThatDoesNotCoverTheCursorResetsConservatively() throws {
        let read = try cursorAtRevisionTenThrough100s()
        // Entries up to revision 11 were pruned; only the 110 s rewrite is still listed.
        let history = [RollingRewrite(revision: 12, fromSeconds: 110)]
        let next = try R.slice(Self.live(R.tenth + [R.seg(11, 110, 119.5)], revision: 12, history: history, base: 11), cursor: read.cursor)
        #expect(next.cursorReset && next.cursorResetReason == "rolling_revised")
    }

    @Test func historyPersistsAcrossSaveAndReloadAndOldDraftsDecodeWithoutIt() async throws {
        // Old draft JSON (no history keys) decodes with nil history.
        let legacy = RollingTranscript(sessionID: R.session, revision: 3, lastRewriteRevision: 3, lastRewriteFromSeconds: 12)
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        object["rewriteHistory"] = nil
        object["rewriteHistoryBaseRevision"] = nil
        let old = try JSONDecoder().decode(RollingTranscript.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.rewriteHistory == nil && old.rewriteHistoryBaseRevision == nil)
        #expect(old.lastRewriteRevision == 3)

        // A draft with history survives the file store (an app or lvtool restart reads it back).
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rrh-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FileMeetingStore(paths: AppPaths(root: root))
        let header = MeetingHeader(id: R.meetingID, title: "Synthetic", createdAt: R.created, origin: HostTime(nanos: 1), sources: [.microphone])
        try await store.create(header)
        let words: [TimedWord] = []
        let segments = R.tenth.map { TranscriptSegment(id: $0.id, source: .microphone, attribution: .unknown(.microphone), start: $0.start, end: $0.end, text: $0.text, words: words) }
        let history = [RollingRewrite(revision: 11, fromSeconds: 10), RollingRewrite(revision: 12, fromSeconds: 110)]
        let draft = RollingTranscript(sessionID: R.session, revision: 12, segments: segments, lastRewriteRevision: 12, lastRewriteFromSeconds: 110,
                                      rewriteHistory: history, rewriteHistoryBaseRevision: 0)
        try await store.saveRolling(draft, for: header.id)
        let reloaded = try await store.loadDocument(header.id)
        #expect(reloaded.rolling?.rewriteHistory == history)
        let record = MeetingRecord(document: reloaded, segments: R.tenth)
        #expect(record.rewriteHistory == history && record.rewriteHistoryBaseRevision == 0)
        let read = try cursorAtRevisionTenThrough100s()
        let next = try R.slice(record, cursor: read.cursor)
        #expect(next.cursorReset, "the 10 s rewrite at revision 11 still invalidates the revision-10 reader after reload")
    }

    @Test func contentFingerprintIsDeterministicAndSensitiveToServedFields() {
        let a = MeetingRecord.contentFingerprint(R.tenth)
        #expect(a == MeetingRecord.contentFingerprint(R.tenth.map { $0 }))
        #expect(a.count == 16)
        var speaker = R.tenth
        speaker[0] = R.seg(0, 0, 9.5, speaker: "Ana")
        var timing = R.tenth
        timing[0] = R.seg(0, 0, 9.6)
        #expect(MeetingRecord.contentFingerprint(speaker) != a)
        #expect(MeetingRecord.contentFingerprint(timing) != a)
        #expect(MeetingRecord.contentFingerprint(Array(R.tenth.dropLast())) != a)
        #expect(MeetingRecord.finalGeneration(R.run, segments: R.tenth).hasPrefix(MeetingRecord.finalGeneration(R.run) + "-"))
        #expect(MeetingRecord.finalRunPart(MeetingRecord.finalGeneration(R.run, segments: R.tenth)) == Substring(R.run.uuidString))
    }
}

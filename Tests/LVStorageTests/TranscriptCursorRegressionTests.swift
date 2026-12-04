import Foundation
import LVCore
@testable import LVStorage
import Testing

/// Regressions for the three transcript-cursor defects found in pre-merge review of a9b5241.
/// This file uses only APIs that already existed there, so it compiles against the old code and
/// demonstrates each bug (the marked expectations fail on a9b5241 and pass with the fix).
@Suite("Transcript cursors: resets replay, rewrites can't hide, edits invalidate")
struct TranscriptCursorRegressionTests {
    static let meetingID = MeetingID(UUID(uuidString: "55555555-5555-5555-5555-555555555555")!)
    static let session = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    static let run = UUID(uuidString: "CCCCCCCC-0000-0000-0000-000000000001")!
    static let created = Date(timeIntervalSince1970: 1_800_000_000)

    static func seg(_ i: Int, _ start: Double, _ end: Double, speaker: String = "Speaker 1", text: String? = nil) -> MeetingRecord.Segment {
        .init(id: "microphone-\(Int(start * 16_000))", start: start, end: end, speaker: speaker, source: "microphone", text: text ?? "Sentence number \(i).")
    }

    /// Ten 10-second segments, alternating speakers: 0–10 … 90–100.
    static let tenth: [MeetingRecord.Segment] = (0..<10).map { seg($0, Double($0) * 10, Double($0) * 10 + 9.5, speaker: $0 % 2 == 0 ? "Speaker 1" : "Speaker 2") }

    static func live(_ segments: [MeetingRecord.Segment], revision: Int, rewriteRevision: Int = 0, rewriteFrom: Double? = nil) -> MeetingRecord {
        MeetingRecord(id: meetingID, title: "Synthetic", createdAt: created, segments: segments, inProgress: true,
                      coveredSeconds: segments.map(\.end).max(), generation: MeetingRecord.rollingGeneration(session),
                      revision: revision, lastRewriteRevision: rewriteRevision, lastRewriteFromSeconds: rewriteFrom)
    }

    static func slice(_ m: MeetingRecord, start: Double? = nil, end: Double? = nil, speaker: String? = nil, cursor: String? = nil, maxChars: Int = 20_000) throws -> TranscriptSlice {
        try MCPServer.sliceTranscript(meeting: m, start: start, end: end, speaker: speaker, cursor: cursor, maxChars: maxChars)
    }

    /// Reads every page from `cursor`, applying resets the way the client contract says:
    /// a reset discards what was held. Returns the rebuilt transcript.
    static func follow(_ m: MeetingRecord, held: [MeetingRecord.Segment], cursor: String?, start: Double? = nil, end: Double? = nil,
                       speaker: String? = nil, maxChars: Int = 20_000) throws -> (segments: [MeetingRecord.Segment], cursor: String, resets: [String]) {
        var current = held
        var next = cursor
        var resets: [String] = []
        while true {
            let page = try slice(m, start: start, end: end, speaker: speaker, cursor: next, maxChars: maxChars)
            if page.cursorReset {
                resets.append(page.cursorResetReason ?? "?")
                current = []
            }
            current += page.segments
            next = page.nextCursor
            if !page.hasMore { return (current, page.nextCursor, resets) }
        }
    }

    // MARK: 1. A reset replays the requested range from its start

    @Test func rollingRevisedResetReplaysFromTheRequestedStartNotTheRewritePoint() throws {
        let first = Self.live(Self.tenth, revision: 1)
        let read = try Self.follow(first, held: [], cursor: nil)
        #expect(read.segments == Self.tenth)

        // Revision 2 retracts the 60–70 s sentence (rewrite from 60 s).
        var revised = Self.tenth
        revised.remove(at: 6)
        let second = Self.live(revised, revision: 2, rewriteRevision: 2, rewriteFrom: 60)
        let reset = try Self.slice(second, cursor: read.cursor)
        #expect(reset.cursorReset)
        #expect(reset.cursorResetReason == "rolling_revised")
        // Bug on a9b5241: the reset page started at 60 s while clients were told to replace
        // everything, dropping 0–60 s.
        #expect(reset.segments.first == Self.tenth[0])
        #expect(reset.segments == revised)
        #expect(reset.appliedStartSeconds == nil)

        // A client following the documented contract ends with exactly the current transcript.
        let rebuilt = try Self.follow(second, held: read.segments, cursor: read.cursor)
        #expect(rebuilt.segments == revised)
        #expect(rebuilt.resets == ["rolling_revised"])
    }

    @Test func resetReplayKeepsTheSameRangeAndSpeakerFilterAndPaginatesFromPageOne() throws {
        let filter = (start: 15.0, end: 85.0, speaker: "Speaker 2")
        let expected = Self.tenth.filter { $0.end > filter.start && $0.start < filter.end && $0.speaker == filter.speaker }
        let first = Self.live(Self.tenth, revision: 1)
        let read = try Self.follow(first, held: [], cursor: nil, start: filter.start, end: filter.end, speaker: filter.speaker, maxChars: 40)
        #expect(read.segments == expected)

        var revised = Self.tenth
        revised[3] = Self.seg(3, 30, 39.5, speaker: "Speaker 2", text: "Rewritten 3.")
        let second = Self.live(revised, revision: 2, rewriteRevision: 2, rewriteFrom: 30)
        let page1 = try Self.slice(second, start: filter.start, end: filter.end, speaker: filter.speaker, cursor: read.cursor, maxChars: 40)
        #expect(page1.cursorReset)
        // Page one of the same filtered range: the first matching segment, more pages follow.
        #expect(page1.segments.first?.id == expected.first?.id)
        #expect(page1.hasMore)
        let rebuilt = try Self.follow(second, held: read.segments, cursor: read.cursor, start: filter.start, end: filter.end, speaker: filter.speaker, maxChars: 40)
        #expect(rebuilt.segments == revised.filter { $0.end > filter.start && $0.start < filter.end && $0.speaker == filter.speaker })
        #expect(rebuilt.resets == ["rolling_revised"])
    }

    // MARK: 2. An earlier rewrite can't be hidden by a later one

    @Test func laterRewriteBeyondTheReaderCannotHideAnEarlierOneInOldMetadata() throws {
        // Reader holds revision 10 through 100 s.
        let atTen = Self.live(Self.tenth, revision: 10)
        let read = try Self.follow(atTen, held: [], cursor: nil)
        // Revision 11 retracted speech at 10 s; revision 12 rewrote at 110 s. A draft without
        // rewrite history only remembers the latest (12 @ 110 s).
        var revised = Self.tenth
        revised.remove(at: 1)
        revised.append(Self.seg(11, 110, 119.5))
        let atTwelve = Self.live(revised, revision: 12, rewriteRevision: 12, rewriteFrom: 110)
        let next = try Self.slice(atTwelve, cursor: read.cursor)
        // Bug on a9b5241: a plain delta, so the reader kept the retracted 10 s sentence forever.
        #expect(next.cursorReset)
        #expect(next.cursorResetReason == "rolling_revised")
        let rebuilt = try Self.follow(atTwelve, held: read.segments, cursor: read.cursor)
        #expect(rebuilt.segments == revised)
    }

    @Test func appendOnlyDeltaIsUnchanged() throws {
        let first = Self.live(Array(Self.tenth.prefix(5)), revision: 1)
        let read = try Self.follow(first, held: [], cursor: nil)
        let second = Self.live(Self.tenth, revision: 2)
        let delta = try Self.slice(second, cursor: read.cursor)
        #expect(!delta.cursorReset)
        #expect(delta.segments == Array(Self.tenth.suffix(5)))
        // A rewrite only *after* what the reader holds (old marker, rewrite from 120 s at rev 3)
        // in a draft that records its rewrite was already covered by revision 2's read.
        let again = try Self.slice(second, cursor: delta.nextCursor)
        #expect(!again.cursorReset && again.segments.isEmpty)
    }

    // MARK: 3. Edits to a final transcript invalidate cursors

    static func document(segments: Int = 10) -> MeetingDocument {
        let header = MeetingHeader(id: meetingID, title: "Synthetic", createdAt: created, origin: HostTime(nanos: 1), sources: [.microphone])
        let words: [TimedWord] = []
        let derived = DerivedTranscript(
            runID: run, createdAt: created, asrModel: ModelDescriptor(kind: .asr, assetSetId: "t", componentId: "asr", revision: "1"), diarizerModel: nil,
            segments: (0..<segments).map { TranscriptSegment(id: "microphone-\($0 * 160_000)", source: .microphone, attribution: .unknown(.microphone), start: Double($0) * 10, end: Double($0) * 10 + 9.5, text: "Sentence number \($0).", words: words) },
            saturatedSources: []
        )
        return MeetingDocument(header: header, derived: derived, edits: MeetingEdits(), trackURLs: [:])
    }

    @Test func finalEditsDeletesRestoresAndRenamesInvalidateCursorsButUnchangedOutputDoesNot() throws {
        let doc = Self.document()
        let rows = Self.tenth
        let original = MeetingRecord(document: doc, segments: rows)
        let read = try Self.follow(original, held: [], cursor: nil)
        #expect(read.segments == rows)

        // Same served output, rebuilt from scratch (e.g. after relaunching lvtool): stable.
        let reloaded = MeetingRecord(document: Self.document(), segments: rows.map { $0 })
        #expect(reloaded.generation == original.generation)
        let quiet = try Self.slice(reloaded, cursor: read.cursor)
        #expect(!quiet.cursorReset && quiet.segments.isEmpty)

        var edited = rows
        edited[2] = Self.seg(2, 20, 29.5, speaker: rows[2].speaker, text: "Corrected sentence.")
        var deleted = rows
        deleted.remove(at: 4)
        var renamed = rows
        renamed[1] = Self.seg(1, 10, 19.5, speaker: "Ana")
        for (name, changed) in [("edit", edited), ("delete", deleted), ("rename", renamed)] {
            let record = MeetingRecord(document: doc, segments: changed)
            let next = try Self.slice(record, cursor: read.cursor)
            // Bug on a9b5241: the generation stayed `final-<run>`, so this was an empty delta.
            #expect(next.cursorReset, "\(name) must invalidate the old cursor")
            #expect(next.cursorResetReason == "edited", "\(name)")
            #expect(next.segments == changed, "\(name): full replay of the edited transcript")
        }

        // Restoring the deleted segment changes the output again (back to the original).
        let afterDelete = try Self.follow(MeetingRecord(document: doc, segments: deleted), held: [], cursor: nil)
        let restored = try Self.slice(MeetingRecord(document: doc, segments: rows), cursor: afterDelete.cursor)
        #expect(restored.cursorReset)
        #expect(restored.segments == rows)
    }

    @Test func cursorsFromOlderBuildsAndOtherTransitionsStillBehave() throws {
        let doc = Self.document()
        let final = MeetingRecord(document: doc, segments: Self.tenth)
        // A final cursor minted before content fingerprints existed (`final-<run>`): one reset.
        let legacy = TranscriptCursor(meetingID: Self.meetingID.description, generation: MeetingRecord.finalGeneration(Self.run), revision: 0,
                                      lastEndMs: 99_500, lastSegmentID: Self.tenth[9].id, ordinal: 9).encode()
        let fromLegacy = try Self.slice(final, cursor: legacy)
        #expect(fromLegacy.cursorReset)
        #expect(fromLegacy.segments == Self.tenth)

        // Rolling → final: `finalized`, full replay of the requested range.
        let live = Self.live(Array(Self.tenth.prefix(6)), revision: 4)
        let liveRead = try Self.follow(live, held: [], cursor: nil, start: 20)
        let finalized = try Self.slice(final, start: 20, cursor: liveRead.cursor)
        #expect(finalized.cursorReset && finalized.cursorResetReason == "finalized")
        #expect(finalized.segments == Self.tenth.filter { $0.end > 20 })

        // A different run: `reprocessed`.
        var otherDoc = doc
        otherDoc = MeetingDocument(header: doc.header, derived: DerivedTranscript(runID: UUID(), createdAt: Self.created, asrModel: doc.derived!.asrModel, diarizerModel: nil, segments: doc.derived!.segments, saturatedSources: []), edits: MeetingEdits(), trackURLs: [:])
        let reprocessed = try Self.slice(MeetingRecord(document: otherDoc, segments: Self.tenth), cursor: fromLegacy.nextCursor)
        #expect(reprocessed.cursorReset && reprocessed.cursorResetReason == "reprocessed")

        // Revision went backwards (stale cursor from the future): `session_changed`, full replay.
        let ahead = TranscriptCursor(meetingID: Self.meetingID.description, generation: MeetingRecord.rollingGeneration(Self.session), revision: 99,
                                     lastEndMs: 50_000, lastSegmentID: Self.tenth[4].id, ordinal: 4).encode()
        let stale = try Self.slice(live, cursor: ahead)
        #expect(stale.cursorReset && stale.cursorResetReason == "session_changed")
        #expect(stale.segments == Array(Self.tenth.prefix(6)))

        // A token for another meeting is rejected outright.
        let foreign = TranscriptCursor(meetingID: UUID().uuidString, generation: final.generation, revision: 0, lastEndMs: -1, lastSegmentID: "", ordinal: -1).encode()
        #expect(throws: TranscriptSliceError.invalidCursor) { try Self.slice(final, cursor: foreign) }
    }
}

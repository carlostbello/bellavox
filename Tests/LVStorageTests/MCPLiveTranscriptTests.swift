import Foundation
import LVCore
@testable import LVStorage
import Testing

@Suite("MCP server: live meetings, cursors and paging")
struct MCPLiveTranscriptTests {
    typealias F = SearchFixtures

    static let liveID = MeetingID(UUID(uuidString: "44444444-4444-4444-4444-444444444444")!)
    static let sessionA = UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!
    static let sessionB = UUID(uuidString: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")!
    static let runA = UUID(uuidString: "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC")!
    static let runB = UUID(uuidString: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD")!

    static func seg(_ id: String, _ start: Double, _ end: Double, _ text: String, speaker: String = "Speaker 1", source: String = "microphone") -> MeetingRecord.Segment {
        .init(id: id, start: start, end: end, speaker: speaker, source: source, text: text)
    }

    static let s1 = seg("microphone-0", 0, 4, "Good morning, this is the standup.")
    static let s2 = seg("systemAudio-64000", 4, 9, "I finished the cursor work.", speaker: "Speaker 2", source: "systemAudio")
    static let s3 = seg("microphone-144000", 9, 12, "Great, what is next?")
    /// Overlaps s3 (starts before its end) but settles later and ends after it.
    static let s4 = seg("systemAudio-176000", 11, 15, "Next is the release checklist.", speaker: "Speaker 2", source: "systemAudio")
    static let s5 = seg("microphone-240000", 15, 18, "Sounds good.")

    static func live(_ segments: [MeetingRecord.Segment], session: UUID = sessionA, revision: Int, covered: Double = 20,
                     rewriteRevision: Int = 0, rewriteFrom: Double? = nil, history: [RollingRewrite]? = nil, inProgress: Bool = true, error: String? = nil) -> MeetingRecord {
        MeetingRecord(id: liveID, title: "Live standup", createdAt: F.date("2026-12-01T15:00:00Z"), segments: segments,
                      transcriptState: inProgress ? nil : .interrupted, inProgress: inProgress, coveredSeconds: covered,
                      generation: MeetingRecord.rollingGeneration(session), revision: revision,
                      lastRewriteRevision: rewriteRevision, lastRewriteFromSeconds: rewriteFrom,
                      rewriteHistory: history, rewriteHistoryBaseRevision: history == nil ? nil : 0, rollingError: error)
    }

    static func final(_ segments: [MeetingRecord.Segment], run: UUID = runA) -> MeetingRecord {
        MeetingRecord(id: liveID, title: "Live standup", createdAt: F.date("2026-12-01T15:00:00Z"),
                      endedAt: F.date("2026-12-01T15:20:00Z"), segments: segments, transcriptState: .final,
                      coveredSeconds: segments.map(\.end).max(), generation: MeetingRecord.finalGeneration(run))
    }

    func server(_ meetings: [MeetingRecord]) -> MCPServer {
        MCPServer(corpus: StaticMeetingCorpus(meetings: meetings), calendar: F.utc, now: { F.fixtureNow })
    }

    func tool(_ server: MCPServer, _ name: String, _ arguments: MCPValue = [:]) async throws -> MCPValue {
        let request: MCPValue = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": .string(name), "arguments": arguments]]
        let response = try #require(await server.handle(request))
        let result = try #require(response["result"])
        #expect(result["isError"] == false)
        return try #require(result["structuredContent"])
    }

    func toolError(_ server: MCPServer, _ name: String, _ arguments: MCPValue) async throws -> String {
        let request: MCPValue = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": .string(name), "arguments": arguments]]
        let result = try #require(await server.handle(request)?["result"])
        #expect(result["isError"] == true)
        guard case .array(let content)? = result["content"] else { return "" }
        return content.first?["text"]?.stringValue ?? ""
    }

    func ids(_ value: MCPValue?) -> [String] {
        guard case .array(let a)? = value?["segments"] else { return [] }
        return a.compactMap { $0["segment_id"]?.stringValue }
    }

    func segmentIDs(_ value: MCPValue) -> [String] {
        guard case .array(let turns)? = value["segments"] else { return [] }
        return turns.flatMap { turn -> [String] in
            guard case .array(let ids)? = turn["segment_ids"] else { return [] }
            return ids.compactMap(\.stringValue)
        }
    }

    func transcript(_ meeting: MeetingRecord, _ extra: [String: MCPValue] = [:]) async throws -> MCPValue {
        var args: [String: MCPValue] = ["meeting_id": .string(Self.liveID.description)]
        for (k, v) in extra { args[k] = v }
        return try await tool(server([meeting]), "get_transcript", .object(args))
    }

    // MARK: protocol

    @Test func negotiatesNewestProtocolVersion() async throws {
        let s = server(F.meetings)
        let response = try #require(await s.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-11-25"]]))
        #expect(response["result"]?["protocolVersion"] == "2025-11-25")
        #expect(MCPServer.latestProtocolVersion == "2025-06-18")
        #expect(MCPServer.supportedProtocolVersions.contains("2025-11-25"))
        let instructions = response["result"]?["instructions"]?.stringValue ?? ""
        #expect(instructions.contains("in_progress") && instructions.contains("cursor"))
    }

    // MARK: list_meetings

    @Test func listMeetingsReportsAndFiltersInProgress() async throws {
        let s = server(F.meetings + [Self.live([Self.s1], revision: 1)])
        let all = try await tool(s, "list_meetings")
        #expect(all["count"] == 3)
        guard case .array(let meetings)? = all["meetings"] else { Issue.record("no meetings"); return }
        let live = try #require(meetings.first { $0["meeting_id"] == .string(Self.liveID.description) })
        #expect(live["in_progress"] == true)
        #expect(live["transcript_state"] == "in_progress")
        #expect(live["covered_seconds"] == .double(20))
        #expect(live["generation"] == .string("rolling-" + Self.sessionA.uuidString))
        // Every pre-existing field is still there.
        for key in ["meeting_id", "uri", "title", "created_at", "ended_at", "duration_seconds", "segment_count", "speakers", "has_notes", "chapter_count"] {
            #expect(live[key] != nil, "missing \(key)")
        }
        let budget = try #require(meetings.first { $0["meeting_id"] == .string(F.budgetID.description) })
        #expect(budget["in_progress"] == false)
        #expect(budget["transcript_state"] == "final")
        #expect(budget["covered_seconds"] == .null)
        #expect(budget["generation"] == "final")

        let finished = try await tool(s, "list_meetings", ["include_in_progress": false])
        #expect(finished["count"] == 2)
        guard case .array(let rest)? = finished["meetings"] else { return }
        #expect(!rest.contains { $0["meeting_id"] == .string(Self.liveID.description) })
        _ = try await toolError(s, "list_meetings", ["include_in_progress": "no"])
    }

    // MARK: get_transcript

    @Test func liveTranscriptCarriesStateFields() async throws {
        let r = try await transcript(Self.live([Self.s1, Self.s2], revision: 7, error: "Live transcription paused"))
        #expect(r["count"] == 2)
        #expect(r["meeting_id"] == .string(Self.liveID.description))
        #expect(r["title"] == "Live standup")
        #expect(r["in_progress"] == true)
        #expect(r["transcript_state"] == "in_progress")
        #expect(r["is_provisional"] == true)
        #expect(r["covered_seconds"] == .double(20))
        #expect(r["generation"] == .string("rolling-" + Self.sessionA.uuidString))
        #expect(r["revision"] == 7)
        #expect(r["has_more"] == false)
        #expect(r["cursor_reset"] == false)
        #expect(r["cursor_reset_reason"] == .null)
        #expect(r["rolling_error"] == "Live transcription paused")
        #expect(r["next_cursor"]?.stringValue?.hasPrefix("v1:") == true)

        let interrupted = try await transcript(Self.live([Self.s1], revision: 2, inProgress: false))
        #expect(interrupted["transcript_state"] == "interrupted")
        #expect(interrupted["is_provisional"] == true)
        #expect(interrupted["in_progress"] == false)

        let final = try await transcript(Self.final([Self.s1]))
        #expect(final["is_provisional"] == false)
        #expect(final["transcript_state"] == "final")
        #expect(final["revision"] == 0)
        #expect(final["rolling_error"] == .null)
    }

    @Test func fromAndToAcceptSecondsAndTimestamps() async throws {
        let meeting = Self.final([Self.s1, Self.s2, Self.s3, Self.s4, Self.s5])
        let expected = ["systemAudio-64000", "microphone-144000", "systemAudio-176000"]
        for (from, to) in [(MCPValue.string("00:05"), MCPValue.string("0:00:12.5")), (.int(5), .double(12.5)), (.string("5"), .string("12.5")),
                           (.string("0:05"), .string("00:00:12.5"))] {
            let r = try await transcript(meeting, ["from": from, "to": to])
            #expect(ids(r) == expected, "from \(from.serialized()) to \(to.serialized())")
        }
        // `from` wins over `start_seconds`; legacy fields still work alone.
        #expect(ids(try await transcript(meeting, ["from": "00:15", "start_seconds": 0])) == ["microphone-240000"])
        #expect(ids(try await transcript(meeting, ["start_seconds": 15])) == ["microphone-240000"])

        let s = server([meeting])
        let id = MCPValue.string(Self.liveID.description)
        #expect(try await toolError(s, "get_transcript", ["meeting_id": id, "from": "soon"]).contains("from"))
        #expect(try await toolError(s, "get_transcript", ["meeting_id": id, "to": "1:75"]).contains("to"))
        _ = try await toolError(s, "get_transcript", ["meeting_id": id, "from": -3])
        _ = try await toolError(s, "get_transcript", ["meeting_id": id, "from": "01:00", "to": "00:30"])
    }

    @Test func maxCharsPagesWholeSegmentsWithCursor() async throws {
        let text = String(repeating: "x", count: 99) + "."
        let segments = (0..<10).map { i in Self.seg("microphone-\(i)", Double(i) * 10, Double(i) * 10 + 8, text, speaker: "A") }
        let meeting = Self.final(segments)
        var seen: [String] = []
        var cursor: MCPValue?
        var pages: [Int] = []
        for _ in 0..<10 {
            var args: [String: MCPValue] = ["max_chars": 500]
            if let cursor { args["cursor"] = cursor }
            let r = try await transcript(meeting, args)
            #expect(r["cursor_reset"] == false)
            seen += segmentIDs(r)
            pages.append(segmentIDs(r).count)
            cursor = r["next_cursor"]
            if r["has_more"] == false { break }
        }
        // 101 chars per segment (text + speaker): four fit in 500.
        #expect(pages == [4, 4, 2])
        #expect(seen == segments.map(\.id))

        // Below the minimum clamps to 500; a single oversized segment is still delivered whole.
        let clamped = try await transcript(meeting, ["max_chars": 10])
        #expect(segmentIDs(clamped).count == 4)
        #expect(clamped["count"] == 1)
        let huge = Self.final([Self.seg("microphone-0", 0, 5, String(repeating: "y", count: 2_000))])
        let one = try await transcript(huge, ["max_chars": 500])
        #expect(one["count"] == 1)
        #expect(one["has_more"] == false)

        // Default budget returns everything for a small transcript.
        let whole = try await transcript(meeting)
        #expect(whole["count"] == 1)
        #expect(segmentIDs(whole) == segments.map(\.id))
    }

    @Test func cursorDeltaReturnsOnlyNewSpeech() async throws {
        let first = try await transcript(Self.live([Self.s1, Self.s2, Self.s3], revision: 1))
        #expect(ids(first) == [Self.s1.id, Self.s2.id, Self.s3.id])
        let cursor1 = try #require(first["next_cursor"])

        // Two more settled turns; s4 overlaps the boundary turn s3 but is new.
        let second = try await transcript(Self.live([Self.s1, Self.s2, Self.s3, Self.s4, Self.s5], revision: 2), ["cursor": cursor1])
        #expect(second["cursor_reset"] == false)
        #expect(ids(second) == [Self.s4.id, Self.s5.id])
        let cursor2 = try #require(second["next_cursor"])

        // Nothing new: empty page, cursor still valid and stable.
        let idle = try await transcript(Self.live([Self.s1, Self.s2, Self.s3, Self.s4, Self.s5], revision: 3), ["cursor": cursor2])
        #expect(idle["count"] == 0)
        #expect(idle["has_more"] == false)
        #expect(idle["cursor_reset"] == false)
        let cursor3 = try #require(idle["next_cursor"])
        let late = Self.seg("systemAudio-300000", 18, 21, "One more thing.", speaker: "Speaker 2", source: "systemAudio")
        let third = try await transcript(Self.live([Self.s1, Self.s2, Self.s3, Self.s4, Self.s5, late], revision: 4), ["cursor": cursor3])
        #expect(ids(third) == [late.id])

        // Speaker filter composes with the delta.
        let filtered = try await transcript(Self.live([Self.s1, Self.s2, Self.s3, Self.s4, Self.s5], revision: 2), ["cursor": cursor1, "speaker": "speaker 2"])
        #expect(ids(filtered) == [Self.s4.id])
    }

    @Test func equalEndTimesNeverRepeatOrSkip() throws {
        let a = Self.seg("microphone-1", 0, 5, "Alpha.")
        let b = Self.seg("systemAudio-1", 1, 5, "Beta.", speaker: "Speaker 2", source: "systemAudio")
        let c = Self.seg("microphone-2", 5, 9, "Gamma.")
        let meeting = Self.final([a, b, c])
        // One segment per page (each costs more than the budget once one is on the page).
        var cursor: String?
        var seen: [String] = []
        for _ in 0..<5 {
            let slice = try MCPServer.sliceTranscript(meeting: meeting, start: nil, end: nil, speaker: nil, cursor: cursor, maxChars: 1)
            seen += slice.segments.map(\.id)
            cursor = slice.nextCursor
            if !slice.hasMore { break }
        }
        #expect(seen == [a.id, b.id, c.id])
        let after = try MCPServer.sliceTranscript(meeting: meeting, start: nil, end: nil, speaker: nil, cursor: cursor, maxChars: 1)
        #expect(after.segments.isEmpty)
        #expect(after.totalMatching == 0)
    }

    @Test func rollingRewriteAtOrBeforeCursorResets() async throws {
        let first = try await transcript(Self.live([Self.s1, Self.s2, Self.s3], revision: 3))
        let cursor = try #require(first["next_cursor"])

        // Delayed echo suppression dropped s2 (at 4–9 s, before the 12 s cursor) at revision 4.
        let revised = Self.live([Self.s1, Self.s3, Self.s4], revision: 4, rewriteRevision: 4, rewriteFrom: 4)
        let r = try await transcript(revised, ["cursor": cursor])
        #expect(r["cursor_reset"] == true)
        #expect(r["cursor_reset_reason"] == "rolling_revised")
        // Full replay of the requested range (everything here), not only from the rewrite point.
        #expect(ids(r) == [Self.s1.id, Self.s3.id, Self.s4.id])
        // The fresh cursor continues normally (no repeated reset for the same rewrite).
        let next = try #require(r["next_cursor"])
        let steady = try await transcript(Self.live([Self.s1, Self.s3, Self.s4, Self.s5], revision: 5, rewriteRevision: 4, rewriteFrom: 4), ["cursor": next])
        #expect(steady["cursor_reset"] == false)
        #expect(ids(steady) == [Self.s5.id])

        // A rewrite entirely after the cursor is just new speech, when the draft's rewrite
        // history proves no other rewrite touched what the reader has.
        let afterCursor = Self.live([Self.s1, Self.s2, Self.s3, Self.s5], revision: 4, rewriteRevision: 4, rewriteFrom: 13,
                                    history: [RollingRewrite(revision: 4, fromSeconds: 13)])
        let plain = try await transcript(afterCursor, ["cursor": cursor])
        #expect(plain["cursor_reset"] == false)
        #expect(ids(plain) == [Self.s5.id])
        // Without that history (a draft from an older build) safety can't be proven: reset.
        let unproven = try await transcript(Self.live([Self.s1, Self.s2, Self.s3, Self.s5], revision: 4, rewriteRevision: 4, rewriteFrom: 13), ["cursor": cursor])
        #expect(unproven["cursor_reset"] == true)
        #expect(segmentIDs(unproven) == [Self.s1.id, Self.s2.id, Self.s3.id, Self.s5.id])
    }

    @Test func generationChangesResetCursor() async throws {
        let live = try await transcript(Self.live([Self.s1, Self.s2], revision: 2))
        let rollingCursor = try #require(live["next_cursor"])

        let finalRecord = Self.final([Self.s1, Self.s2, Self.s3])
        let finalized = try await transcript(finalRecord, ["cursor": rollingCursor])
        #expect(finalized["cursor_reset"] == true)
        #expect(finalized["cursor_reset_reason"] == "finalized")
        #expect(ids(finalized) == [Self.s1.id, Self.s2.id, Self.s3.id])
        #expect(finalized["transcript_state"] == "final")
        // A finalized reset still honours the requested range.
        let ranged = try await transcript(finalRecord, ["cursor": rollingCursor, "from": "00:09"])
        #expect(ids(ranged) == [Self.s3.id])

        let finalCursor = try #require(finalized["next_cursor"])
        let steady = try await transcript(finalRecord, ["cursor": finalCursor])
        #expect(steady["cursor_reset"] == false)
        #expect(steady["count"] == 0)

        let reprocessed = try await transcript(Self.final([Self.s1, Self.s3], run: Self.runB), ["cursor": finalCursor])
        #expect(reprocessed["cursor_reset"] == true)
        #expect(reprocessed["cursor_reset_reason"] == "reprocessed")
        #expect(ids(reprocessed) == [Self.s1.id, Self.s3.id])

        let newSession = try await transcript(Self.live([Self.s5], session: Self.sessionB, revision: 1), ["cursor": rollingCursor])
        #expect(newSession["cursor_reset"] == true)
        #expect(newSession["cursor_reset_reason"] == "session_changed")
        #expect(ids(newSession) == [Self.s5.id])
    }

    @Test func invalidCursorIsAToolError() async throws {
        let meeting = Self.live([Self.s1], revision: 1)
        let s = server([meeting])
        let id = MCPValue.string(Self.liveID.description)
        let valid = TranscriptCursor(generation: meeting.generation, revision: 1, lastEndMs: 4_000, lastSegmentID: Self.s1.id, ordinal: 0).encode()
        var tampered = valid
        tampered.removeLast(3)
        tampered += "!!!"
        for bad in ["garbage", "v1:", "v1:!!!", "v2:" + valid.dropFirst(3), tampered, "v1:" + Data("{}".utf8).base64EncodedString()] {
            let message = try await toolError(s, "get_transcript", ["meeting_id": id, "cursor": .string(bad)])
            #expect(message.contains("cursor"), "accepted \(bad)")
        }
        _ = try await toolError(s, "get_transcript", ["meeting_id": id, "cursor": 5])
        #expect(throws: TranscriptSliceError.invalidCursor) {
            try MCPServer.sliceTranscript(meeting: meeting, start: nil, end: nil, speaker: nil, cursor: "nope", maxChars: 500)
        }
        #expect(throws: TranscriptSliceError.invalidRange) {
            try MCPServer.sliceTranscript(meeting: meeting, start: 5, end: 1, speaker: nil, cursor: nil, maxChars: 500)
        }
    }

    // MARK: resources

    @Test func markdownMarksProvisionalDrafts() {
        let live = MCPServer.markdown(Self.live([Self.s1], revision: 1, covered: 3725))
        #expect(live.contains("- Status: Recording in progress (provisional draft)"))
        #expect(live.contains("- Covered through: 01:02:05"))

        let interrupted = MCPServer.markdown(Self.live([Self.s1], revision: 1, covered: 61, inProgress: false))
        #expect(interrupted.contains("- Status: Interrupted (provisional draft)"))
        #expect(interrupted.contains("- Covered through: 00:01:01"))

        let final = MCPServer.markdown(Self.final([Self.s1]))
        #expect(!final.contains("- Status:"))
        #expect(!final.contains("Covered through"))
        #expect(!MCPServer.markdown(F.budget).contains("- Status:"))
    }

    @Test func resourceReadServesLiveBanner() async throws {
        let s = server([Self.live([Self.s1], revision: 1)])
        let response = try #require(await s.handle(["jsonrpc": "2.0", "id": 2, "method": "resources/read",
                                                     "params": ["uri": .string(MCPServer.resourceScheme + Self.liveID.description)]]))
        guard case .array(let contents)? = response["result"]?["contents"] else { Issue.record("no contents"); return }
        let text = contents.first?["text"]?.stringValue ?? ""
        #expect(text.contains("- Status: Recording in progress (provisional draft)"))
        #expect(text.contains("**[00:00:00] Speaker 1:** Good morning, this is the standup."))
    }
}

@Suite("Transcript slicing helpers")
struct TranscriptSliceHelperTests {
    @Test func parsesTimeOffsets() {
        let cases: [(String, Double?)] = [
            ("12.5", 12.5), ("90", 90), (" 0 ", 0), ("01:30", 90), ("1:30", 90), ("90:00", 5400),
            ("1:02:03.5", 3723.5), ("00:00:12.5", 12.5), ("10:00:00", 36_000),
            ("", nil), ("-5", nil), ("1:60", nil), ("1:61:00", nil), ("1:2:3:4", nil), ("abc", nil), ("1.5:00", nil),
            ("1:", nil), (":30", nil), ("1..2", nil), (".5", nil), ("5.", nil), ("1e3", nil), ("inf", nil),
        ]
        for (raw, expected) in cases {
            #expect(MCPServer.parseTimeOffset(raw) == expected, "\(raw)")
        }
    }

    @Test func cursorRoundTripsAndRejectsMalformed() {
        let cursor = TranscriptCursor(generation: "rolling-\(UUID().uuidString)", revision: 12, lastEndMs: 123_456, lastSegmentID: "systemAudio-80000", ordinal: 41)
        let encoded = cursor.encode()
        #expect(encoded.hasPrefix("v1:"))
        #expect(!encoded.contains("=") && !encoded.contains("+") && !encoded.contains("/"))
        #expect(TranscriptCursor.decode(encoded) == cursor)
        let start = TranscriptCursor(generation: "empty", revision: 0, lastEndMs: -1, lastSegmentID: "", ordinal: -1)
        #expect(TranscriptCursor.decode(start.encode()) == start)

        #expect(TranscriptCursor.decode("") == nil)
        #expect(TranscriptCursor.decode("v1:") == nil)
        #expect(TranscriptCursor.decode("v1:a") == nil)
        #expect(TranscriptCursor.decode(String(repeating: "A", count: 5_000)) == nil)
        // Inconsistent or out-of-range fields.
        #expect(TranscriptCursor.decode(TranscriptCursor(generation: "", revision: 0, lastEndMs: 0, lastSegmentID: "x", ordinal: 0).encode()) == nil)
        #expect(TranscriptCursor.decode(TranscriptCursor(generation: "g", revision: -1, lastEndMs: 0, lastSegmentID: "x", ordinal: 0).encode()) == nil)
        #expect(TranscriptCursor.decode(TranscriptCursor(generation: "g", revision: 0, lastEndMs: 0, lastSegmentID: "", ordinal: 3).encode()) == nil)
        #expect(TranscriptCursor.decode(TranscriptCursor(generation: "g", revision: 0, lastEndMs: -9, lastSegmentID: "x", ordinal: 0).encode()) == nil)
    }

    @Test func sliceReportsAppliedStartAndTotals() throws {
        typealias L = MCPLiveTranscriptTests
        let meeting = L.live([L.s1, L.s2, L.s3], revision: 1)
        let plain = try MCPServer.sliceTranscript(meeting: meeting, start: 5, end: nil, speaker: nil, cursor: nil, maxChars: 20_000)
        #expect(plain.appliedStartSeconds == 5)
        #expect(plain.totalMatching == 2)
        #expect(plain.segments.map(\.id) == [L.s2.id, L.s3.id])
        #expect(!plain.cursorReset)

        let revised = L.live([L.s1, L.s3], revision: 2, rewriteRevision: 2, rewriteFrom: 6)
        let reset = try MCPServer.sliceTranscript(meeting: revised, start: nil, end: nil, speaker: nil, cursor: plain.nextCursor, maxChars: 20_000)
        #expect(reset.cursorReset)
        #expect(reset.cursorResetReason == "rolling_revised")
        // A reset replays the requested range from its start (here: everything), never only the
        // part after the rewrite point.
        #expect(reset.appliedStartSeconds == nil)
        #expect(reset.segments.map(\.id) == [L.s1.id, L.s3.id])

        // An empty first read with a range leaves the cursor at the range start, not before it.
        let empty = L.live([], revision: 0)
        let none = try MCPServer.sliceTranscript(meeting: empty, start: 30, end: nil, speaker: nil, cursor: nil, maxChars: 500)
        #expect(none.segments.isEmpty)
        let decoded = try #require(TranscriptCursor.decode(none.nextCursor))
        #expect(decoded.lastEndMs == 30_000)
        #expect(decoded.ordinal == -1)

        // A cursor minted for one meeting is rejected when passed to another meeting.
        let other = MeetingRecord(id: MeetingID(), title: "Other", createdAt: SearchFixtures.fixtureNow, endedAt: SearchFixtures.fixtureNow, segments: [L.s1])
        #expect(throws: TranscriptSliceError.invalidCursor) {
            try MCPServer.sliceTranscript(meeting: other, start: nil, end: nil, speaker: nil, cursor: plain.nextCursor, maxChars: 20_000)
        }
    }
}

@Suite("Meeting record live metadata")
struct MeetingRecordLiveMetadataTests {
    @Test func existingInitializersKeepDefaults() {
        let header = MeetingHeader(title: "T", createdAt: SearchFixtures.fixtureNow, origin: HostTime(nanos: 1), sources: [.microphone])
        let empty = MeetingRecord(header: header)
        #expect(empty.transcriptState == .none)
        #expect(!empty.inProgress)
        #expect(empty.coveredSeconds == nil)
        #expect(empty.generation == "final")
        #expect(empty.revision == 0)
        #expect(empty.lastRewriteRevision == 0)
        #expect(empty.lastRewriteFromSeconds == nil)
        #expect(empty.rollingError == nil)
        #expect(!empty.isProvisional)

        #expect(SearchFixtures.budget.transcriptState == .final)
        #expect(SearchFixtures.design.transcriptState == .final)
        var ended = header
        ended.endedAt = SearchFixtures.fixtureNow
        #expect(MeetingRecord(header: ended).transcriptState == .final)
        #expect(MeetingRecord(id: MeetingID(), title: "x", createdAt: SearchFixtures.fixtureNow, inProgress: true).transcriptState == .inProgress)
    }

    @Test func documentWithoutAnyTranscript() {
        let header = MeetingHeader(title: "T", createdAt: SearchFixtures.fixtureNow, origin: HostTime(nanos: 1), sources: [.microphone])
        let active = MeetingDocument(header: header, derived: nil, edits: MeetingEdits(), trackURLs: [:], isRecordingActive: true)
        let record = MeetingRecord(document: active, segments: [])
        #expect(record.transcriptState == .inProgress)
        #expect(record.inProgress)
        #expect(record.generation == MeetingRecord.emptyGeneration)
        #expect(record.coveredSeconds == nil)

        var ended = header
        ended.endedAt = SearchFixtures.fixtureNow
        let stopped = MeetingRecord(document: MeetingDocument(header: ended, derived: nil, edits: MeetingEdits(), trackURLs: [:]), segments: [])
        #expect(stopped.transcriptState == .none)
        #expect(!stopped.isProvisional)
    }
}

import Foundation
import LVCore
import LVTestSupport
import Synchronization
import Testing
@testable import LVMeetings

/// Scripted judge: answers in order, records the windows it saw.
final class ScriptedJudge: MeetingTopicJudging {
    private let state: Mutex<(answers: [MeetingTopicJudgement?], windows: [MeetingTopicWindow])>
    let delay: Duration?

    init(_ answers: [MeetingTopicJudgement?], delay: Duration? = nil) {
        state = Mutex((answers, []))
        self.delay = delay
    }

    private let callCount = Mutex(0)
    var windows: [MeetingTopicWindow] { state.withLock { $0.windows } }
    var calls: Int { callCount.withLock { $0 } }

    func judge(_ window: MeetingTopicWindow) async -> MeetingTopicJudgement? {
        callCount.withLock { $0 += 1 }
        if let delay { try? await Task.sleep(for: delay) }
        return state.withLock { s in
            s.windows.append(window)
            return s.answers.isEmpty ? nil : s.answers.removeFirst()
        }
    }
}

/// One line every 10 s from `from` to `to` (exclusive), with a topic word.
private func lines(_ topic: String, from: Double, to: Double) -> [MeetingTranscriptLine] {
    stride(from: from, to: to, by: 10).map { MeetingTranscriptLine(start: $0, end: $0 + 8, text: "We discuss \(topic) at \(Int($0)) seconds.") }
}

@Suite struct MeetingChapterDetectorTests {
    @Test func windowsOpenEveryThreeMinutesOfSettledTranscript() {
        var detector = MeetingChapterDetector()
        detector.ingest(lines("budget", from: 0, to: 170))
        #expect(detector.nextWindow() == nil) // settled through 168 s
        detector.ingest(lines("budget", from: 170, to: 200))
        let window = detector.nextWindow()
        #expect(window?.windowStart == 0)
        #expect(window?.windowEnd == 180)
        #expect(window?.currentChapterTitle == nil)
        #expect(window?.excerpt.contains("budget at 170 seconds") == true)
        #expect(window?.excerpt.contains("at 180 seconds") == false)
    }

    @Test func firstNewChapterThenContinueThenShift() {
        var detector = MeetingChapterDetector()
        detector.ingest(lines("budget", from: 0, to: 600), settledThrough: 600)

        let w1 = detector.nextWindow()!
        detector.apply(.newChapter(title: "Budget review"), to: w1)
        let w2 = detector.nextWindow()!
        #expect(w2.currentChapterTitle == "Budget review")
        #expect(!w2.previousExcerpt.isEmpty)
        detector.apply(.continued, to: w2)
        let w3 = detector.nextWindow()!
        detector.apply(.newChapter(title: "Hiring plan"), to: w3)
        #expect(detector.nextWindow() == nil) // 540 + 180 > 600

        #expect(detector.chapters == [
            MeetingChapter(id: "chapter-0", title: "Budget review", startSeconds: 0, endSeconds: 360),
            MeetingChapter(id: "chapter-360000", title: "Hiring plan", startSeconds: 360, endSeconds: 540),
        ])
        let final = detector.finish(endSeconds: 610)
        #expect(final.last?.endSeconds == 610)
        #expect(detector.isFinished)
    }

    @Test func nilJudgementBeforeFirstChapterLeavesSpanUncoveredForLaterChapter() {
        var detector = MeetingChapterDetector()
        detector.ingest(lines("intro", from: 0, to: 400), settledThrough: 400)
        detector.apply(nil, to: detector.nextWindow()!)
        #expect(detector.chapters.isEmpty)
        detector.apply(.newChapter(title: "Kickoff"), to: detector.nextWindow()!)
        #expect(detector.chapters == [MeetingChapter(id: "chapter-0", title: "Kickoff", startSeconds: 0, endSeconds: 360)])
    }

    @Test func shiftSnapsToFirstPauseClearOfOverlappingSpeech() {
        var detector = MeetingChapterDetector()
        detector.ingest([
            MeetingTranscriptLine(start: 0, end: 5, text: "Budget"),
            MeetingTranscriptLine(start: 176, end: 184, text: "Last budget question"),
            MeetingTranscriptLine(start: 181, end: 187, text: "Answer over the question"),
            MeetingTranscriptLine(start: 193, end: 205, text: "Hiring"),
        ], settledThrough: 360)
        detector.apply(.newChapter(title: "Budget"), to: detector.nextWindow()!)
        detector.apply(.newChapter(title: "Hiring"), to: detector.nextWindow()!)
        #expect(detector.chapters.map(\.startSeconds) == [0, 193])
        #expect(detector.chapters.map(\.endSeconds) == [193, 360])
        #expect(detector.chapters.last?.id == MeetingChapter.stableID(startSeconds: 193))
    }

    @Test func modelUnavailableThroughoutYieldsNoChapters() {
        var detector = MeetingChapterDetector()
        detector.ingest(lines("x", from: 0, to: 1000), settledThrough: 1000)
        while let window = detector.nextWindow() { detector.apply(nil, to: window) }
        #expect(detector.finish(endSeconds: 1000).isEmpty)
    }

    @Test func sameTitleIsContinuationAndTitlesAreSanitized() {
        var detector = MeetingChapterDetector()
        detector.ingest(lines("x", from: 0, to: 540), settledThrough: 540)
        detector.apply(.newChapter(title: "  \"Budget   review.\" "), to: detector.nextWindow()!)
        detector.apply(.newChapter(title: "budget REVIEW"), to: detector.nextWindow()!)
        detector.apply(.newChapter(title: "   "), to: detector.nextWindow()!)
        #expect(detector.chapters.map(\.title) == ["Budget review"])
        #expect(detector.chapters.first?.endSeconds == 540)

        var long = MeetingChapterDetector(configuration: .init(maximumTitleCharacters: 10))
        long.ingest(lines("x", from: 0, to: 200))
        long.apply(.newChapter(title: "An extremely long chapter title"), to: long.nextWindow()!)
        #expect(long.chapters.first?.title == "An extreme")
    }

    @Test func silentWindowDoesNotCreateChapter() {
        var detector = MeetingChapterDetector()
        detector.ingest([], settledThrough: 200)
        let window = detector.nextWindow()!
        #expect(window.excerpt.isEmpty)
        detector.apply(.newChapter(title: "Ghost"), to: window)
        #expect(detector.chapters.isEmpty)
        #expect(detector.windowStart == 180)
    }

    @Test func staleWindowsAreIgnoredAndOldLinesDropped() {
        var detector = MeetingChapterDetector()
        detector.ingest(lines("a", from: 0, to: 400), settledThrough: 400)
        let w1 = detector.nextWindow()!
        detector.apply(.newChapter(title: "A"), to: w1)
        detector.apply(.newChapter(title: "B"), to: w1) // stale
        #expect(detector.chapters.map(\.title) == ["A"])
        // Late lines for an already-judged span are ignored.
        detector.ingest([MeetingTranscriptLine(start: 10, end: 12, text: "late")])
        #expect(detector.nextWindow()?.excerpt.contains("late") == false)
    }

    @Test func maximumChaptersCapsShifts() {
        var detector = MeetingChapterDetector(configuration: .init(maximumChapters: 2))
        detector.ingest(lines("x", from: 0, to: 720), settledThrough: 720)
        for title in ["One", "Two", "Three", "Four"] {
            detector.apply(.newChapter(title: title), to: detector.nextWindow()!)
        }
        #expect(detector.chapters.map(\.title) == ["One", "Two"])
        #expect(detector.chapters.last?.endSeconds == 720)
    }

    @Test func finalPartialWindow() {
        var detector = MeetingChapterDetector()
        detector.ingest(lines("x", from: 0, to: 230), settledThrough: 230)
        detector.apply(.newChapter(title: "One"), to: detector.nextWindow()!)
        #expect(detector.finalWindow(endSeconds: 220) == nil) // 40 s < 45 s minimum
        let tail = detector.finalWindow(endSeconds: 230)
        #expect(tail?.windowStart == 180)
        #expect(tail?.windowEnd == 230)
        detector.apply(.newChapter(title: "Wrap-up"), to: tail!)
        detector.finish(endSeconds: 230)
        #expect(detector.chapters.map(\.title) == ["One", "Wrap-up"])
        #expect(detector.chapters.map(\.endSeconds) == [180, 230])
        // After finish, nothing changes.
        detector.ingest(lines("y", from: 230, to: 600), settledThrough: 600)
        #expect(detector.nextWindow() == nil)
    }

    @Test func excerptIsBoundedAndCoversWholeWindow() {
        var detector = MeetingChapterDetector(configuration: .init(maximumExcerptCharacters: 300))
        let dense = stride(from: 0.0, to: 180, by: 1).map { MeetingTranscriptLine(start: $0, end: $0 + 0.9, text: "Word number \(Int($0)) here.") }
        detector.ingest(dense, settledThrough: 180)
        let excerpt = detector.nextWindow()!.excerpt
        #expect(excerpt.count <= 300)
        #expect(excerpt.contains("Word number 0 here."))
        #expect(excerpt.contains("Word number 179 here."))
    }
}

@Suite struct LiveChapterTrackerTests {
    @Test func judgesReadyWindowsInOrderAndFinishes() async {
        let judge = ScriptedJudge([.newChapter(title: "Budget"), .continued, .newChapter(title: "Hiring"), .newChapter(title: "Wrap-up")])
        let tracker = LiveChapterTracker(judge: judge)
        await tracker.ingest(lines("budget", from: 0, to: 300))
        #expect(await tracker.chapters.map(\.title) == ["Budget"])
        await tracker.ingest(lines("hiring", from: 300, to: 600))
        #expect(await tracker.chapters.map(\.title) == ["Budget", "Hiring"])
        let final = await tracker.finish(endSeconds: 600)
        #expect(final.map(\.title) == ["Budget", "Hiring", "Wrap-up"])
        #expect(final.map(\.startSeconds) == [0, 360, 540])
        #expect(final.last?.endSeconds == 600)
        #expect(judge.windows.map(\.windowEnd) == [180, 360, 540, 600])
    }

    @Test func emptyWindowsSkipTheJudge() async {
        let judge = ScriptedJudge([.newChapter(title: "Late start")])
        let tracker = LiveChapterTracker(judge: judge)
        await tracker.ingest([], settledThrough: 360)
        await tracker.ingest(lines("x", from: 360, to: 560))
        #expect(judge.windows.count == 1)
        #expect(await tracker.chapters == [MeetingChapter(id: "chapter-0", title: "Late start", startSeconds: 0, endSeconds: 540)])
    }

    @Test func finishWaitsForInFlightDrain() async {
        let judge = ScriptedJudge([.newChapter(title: "A"), .newChapter(title: "B"), .newChapter(title: "C")], delay: .milliseconds(30))
        let tracker = LiveChapterTracker(judge: judge)
        let first = Task { await tracker.ingest(lines("a", from: 0, to: 400)) }
        while judge.calls == 0 { try? await Task.sleep(for: .milliseconds(1)) }
        // Both arrive while the first window is being judged.
        async let second: [MeetingChapter] = tracker.ingest(lines("b", from: 400, to: 410))
        async let final: [MeetingChapter] = tracker.finish(endSeconds: 420)
        _ = await second
        let chapters = await final
        _ = await first.value
        #expect(chapters.map(\.title) == ["A", "B", "C"])
        #expect(chapters.map(\.startSeconds) == [0, 180, 360])
        #expect(judge.windows.map(\.windowEnd) == [180, 360, 420])
    }
}

@Suite struct MeetingIntelligencePersistenceTests {
    @Test func headerWithoutIntelligenceFieldsStillDecodes() throws {
        // A header encoded without the new fields is byte-for-byte what schema-v1 files contain.
        let legacy = try JSONEncoder().encode(MeetingFixtures.header(sources: [.microphone]))
        let object = try #require(try JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        #expect(object["notes"] == nil && object["chapters"] == nil && object["calendar"] == nil)
        let header = try JSONDecoder().decode(MeetingHeader.self, from: legacy)
        #expect(header.title == "Weekly sync")
        #expect(header.notes == nil && header.chapters == nil && header.calendar == nil)
        #expect(object["tags"] == nil && header.tags == nil)
    }

    @Test func intelligenceFieldsRoundTrip() throws {
        var header = MeetingFixtures.header(sources: [.microphone])
        header.calendar = MeetingCalendarContext(eventIdentifier: "e", title: "Sync", attendees: [MeetingAttendee(name: "Ada", email: "ada@example.com")], start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 1800), provider: .googleMeet, joinURL: URL(string: "https://meet.google.com/abc-defg-hij"))
        header.notes = MeetingNotes(title: "Plan", summary: "We planned.", generatedAt: Date(timeIntervalSince1970: 10), isProvisional: false)
        header.chapters = [MeetingChapter(id: "chapter-0", title: "Plan", startSeconds: 0, endSeconds: 180, summary: nil)]
        header.tags = ["Planning", "Team sync"]
        let data = try JSONEncoder().encode(header)
        #expect(try JSONDecoder().decode(MeetingHeader.self, from: data) == header)
    }

    @Test func tagsNormalizeAndCapAtTwentyDistinctLabels() {
        let tags = MeetingHeader.normalizedTags(["  Team\n sync ", "TEAM SYNC", " ", "Roadmap"]
            + (1...25).map { "Tag \($0)" })
        #expect(tags.count == 20)
        #expect(Array(tags.prefix(3)) == ["Team sync", "Roadmap", "Tag 1"])
        #expect(tags.last == "Tag 18")
    }

    @Test func sessionStoresCalendarAndLiveIntelligence() async throws {
        let store = MemoryMeetingStore()
        let session = MeetingSession(store: store, capture: ScriptedMeetingCapture(events: []), clock: ManualClock(start: MeetingFixtures.origin))
        let calendar = MeetingCalendarContext(eventIdentifier: "e", title: "Sync", start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 1800), provider: .zoom)
        let id = try await session.start(title: "Sync", sources: [.microphone], calendar: calendar)
        #expect(await store.headers[id]?.calendar == calendar)

        let notes = MeetingNotes(title: "Provisional", summary: "", generatedAt: Date(timeIntervalSince1970: 5), isProvisional: true)
        try await session.updateIntelligence(notes: notes)
        try await session.updateIntelligence(chapters: [MeetingChapter(id: "chapter-0", title: "Intro", startSeconds: 0, endSeconds: 180)])
        #expect(await store.headers[id]?.notes == notes)
        #expect(await store.headers[id]?.chapters?.map(\.title) == ["Intro"])

        let summary = try await session.stop()
        #expect(summary.header.notes == notes)
        #expect(summary.header.chapters?.count == 1)
        #expect(summary.header.calendar == calendar)
        await #expect(throws: MeetingSessionError.notRecording) { try await session.updateIntelligence(notes: notes) }
    }
}

@Suite struct MeetingExcerptTests {
    @Test func boundedHeadAndTail() {
        #expect(MeetingExcerpt.bounded("short", maxCharacters: 10) == "short")
        let cut = MeetingExcerpt.bounded(String(repeating: "a", count: 50) + String(repeating: "b", count: 50), maxCharacters: 21)
        #expect(cut.count == 21)
        #expect(cut.hasPrefix("aaaa") && cut.hasSuffix("bbbb") && cut.contains("…"))
        #expect(MeetingExcerpt.bounded("abcdef", maxCharacters: 0) == "")
    }

    @Test func linesSampledEvenlyWithinBudget() {
        let input = (0..<100).map { MeetingTranscriptLine(start: Double($0), end: Double($0) + 1, text: "  line\n\($0)  ") }
        let all = MeetingExcerpt.lines(input, maxCharacters: 10_000)
        #expect(all.split(separator: "\n").count == 100)
        #expect(all.hasPrefix("line 0\nline 1\n"))
        let small = MeetingExcerpt.lines(input, maxCharacters: 80)
        #expect(small.count <= 80)
        #expect(small.hasPrefix("line 0"))
        #expect(small.hasSuffix("line 99"))
        #expect(MeetingExcerpt.lines([], maxCharacters: 50) == "")
        #expect(MeetingExcerpt.lines([MeetingTranscriptLine(start: 0, end: 1, text: String(repeating: "x", count: 500))], maxCharacters: 40).count <= 40)
    }
}

@Suite struct PostFinalizeChapterTests {
    /// One finalized segment every 10 s, alternating sources, unsorted on purpose.
    private func segments(_ topic: String, from: Double, to: Double) -> [TranscriptSegment] {
        stride(from: from, to: to, by: 10).map { t in
            let source: CaptureSourceID = Int(t / 10) % 2 == 0 ? .microphone : .systemAudio
            return TranscriptSegment(id: "\(source.rawValue)-\(Int(t * 100))", source: source, attribution: .unknown(source),
                                     start: t, end: t + 8, text: "We discuss \(topic) at \(Int(t)) seconds.", words: [])
        }
    }

    @Test func detectsChaptersFromFinalizedSegmentsWithoutALiveTranscript() async {
        let all = (segments("budget", from: 0, to: 360) + segments("hiring", from: 360, to: 600)).reversed()
        let judge = ScriptedJudge([.newChapter(title: "Budget"), .continued, .newChapter(title: "Hiring"), .continued])
        let chapters = await MeetingChapterDetector.detectChapters(from: Array(all), judge: judge)
        // Windows 0-180, 180-360, 360-540, then the 540-598 tail (>= 45 s).
        #expect(judge.calls == 4)
        #expect(chapters.map(\.title) == ["Budget", "Hiring"])
        #expect(chapters.first?.startSeconds == 0)
        #expect(chapters.first?.endSeconds == 360)
        #expect(chapters.last?.startSeconds == 360)
        #expect(chapters.last?.endSeconds == 598)
        #expect(judge.windows.first?.excerpt.contains("budget at 0 seconds") == true)
    }

    @Test func emptyOrJudgeUnavailableYieldsNoChapters() async {
        #expect(await MeetingChapterDetector.detectChapters(from: [TranscriptSegment](), judge: ScriptedJudge([])).isEmpty)
        let unavailable = ScriptedJudge([nil, nil, nil])
        #expect(await MeetingChapterDetector.detectChapters(from: segments("budget", from: 0, to: 400), judge: unavailable).isEmpty)
    }

    @Test func visibleRowsHonourEditsAndDeletions() async {
        let segs = segments("budget", from: 0, to: 200)
        var edits = MeetingEdits()
        edits.deletedSegments = Set(segs.filter { $0.start >= 100 }.map(\.id))
        let model = MeetingDocumentModel(header: MeetingFixtures.header(sources: [.microphone, .systemAudio]),
                                         derived: DerivedTranscript(asrModel: MeetingFixtures.asrModel, diarizerModel: nil, segments: segs, saturatedSources: []),
                                         edits: edits)
        let judge = ScriptedJudge([.newChapter(title: "Budget")])
        let chapters = await MeetingChapterDetector.detectChapters(from: model.rows, judge: judge)
        // Only the first 100 s are visible: one tail window 0-98.
        #expect(chapters.map(\.title) == ["Budget"])
        #expect(chapters.first?.endSeconds == 98)
        #expect(judge.windows.first?.excerpt.contains("at 150 seconds") == false)
    }
}

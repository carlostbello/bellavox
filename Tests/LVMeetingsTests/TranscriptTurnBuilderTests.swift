import LVCore
import Testing
@testable import LVMeetings

@Suite struct TranscriptTurnBuilderTests {
    private func entry(_ id: String, _ start: Double, _ end: Double, _ text: String,
                       source: CaptureSourceID = .microphone, speaker: SpeakerKey? = nil) -> TranscriptTurn {
        TranscriptTurn(id: id, source: source.rawValue, speaker: speaker,
                       speakerLabel: source == .microphone ? "You" : "Alex", start: start, end: end, text: text)
    }

    @Test func coalescesAtThreeSecondsButSplitsAfterwardOrOnATrackChange() {
        let turns = TranscriptTurnBuilder.build([
            entry("one", 0, 1, " First. "),
            entry("two", 4, 5, "At boundary."),
            entry("three", 8.001, 9, "Past boundary."),
            entry("four", 9.5, 10, "Other track.", source: .systemAudio)
        ])
        #expect(turns.map(\.text) == ["First. At boundary.", "Past boundary.", "Other track."])
        #expect(turns.map(\.segmentIDs) == [["one", "two"], ["three"], ["four"]])
        #expect(turns.first?.start == 0)
        #expect(turns.first?.end == 5)
    }

    @Test func repairsCasingAtSubHalfSecondSeamsOnly() {
        let turns = TranscriptTurnBuilder.build([
            entry("a", 0, 1, "we should probably do."),
            entry("b", 1.2, 2, "Onboarding audits."),
            entry("c", 2.4, 3, "Maybe later.")
        ])
        // 200 ms seam: Hex pause_casing drops the dangling period and lowers the clip capital.
        // 400 ms after a real sentence end: the capital stays.
        #expect(turns.map(\.text) == ["we should probably do onboarding audits. Maybe later."])
        let spaced = TranscriptTurnBuilder.build([
            entry("a", 0, 1, "we should probably do."),
            entry("b", 1.6, 2, "Onboarding audits.")
        ])
        #expect(spaced.map(\.text) == ["we should probably do. Onboarding audits."])
    }

    @Test func sameNameDoesNotMergeDifferentSpeakersAndInterleavingBreaksTurns() {
        let a = SpeakerKey(source: .systemAudio, slot: 0)
        let b = SpeakerKey(source: .systemAudio, slot: 1)
        let turns = TranscriptTurnBuilder.build([
            entry("a1", 0, 1, "First voice.", source: .systemAudio, speaker: a),
            entry("b1", 1, 2, "Same name.", source: .systemAudio, speaker: b),
            entry("mic", 2, 3, "You."),
            entry("b2", 3, 4, "Same voice.", source: .systemAudio, speaker: b)
        ])
        #expect(turns.map(\.id) == ["a1", "b1", "mic", "b2"])
    }

    @Test func punctuationAndOverlapsJoinWithOriginalIDsAndLatestEnd() {
        let turns = TranscriptTurnBuilder.build([
            entry("a", 0, 1, "  Hello "),
            entry("b", 0.6, 0.8, " , world! "),
            entry("c", 1.1, 1.2, "("),
            entry("d", 1.2, 1.3, "aside"),
            entry("e", 1.3, 1.5, ")"),
            entry("f", 1.4, 1.45, "   ")
        ])
        #expect(turns.count == 1)
        #expect(turns.first?.text == "Hello, world! (aside)")
        #expect(turns.first?.end == 1.5)
        #expect(turns.first?.segmentIDs == ["a", "b", "c", "d", "e", "f"])
    }

    @Test func searchWordCapStartsANewPassageWithoutDroppingText() {
        let turns = TranscriptTurnBuilder.build([
            entry("a", 0, 1, "one two three"),
            entry("b", 1, 2, "four five"),
            entry("c", 2, 3, "six seven")
        ], maxWords: 5)
        #expect(turns.map(\.text) == ["one two three four five", "six seven"])
    }
}

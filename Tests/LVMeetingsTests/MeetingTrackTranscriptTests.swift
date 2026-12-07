import LVCore
import Testing
@testable import LVMeetings

/// Word seam and commit cases from Hex src/meeting/transcript.rs.
@Suite struct MeetingTrackTranscriptTests {
    private func chunk(_ start: Int, _ length: Int, overlap: Int = 0, tail: Int = 0) -> MeetingChunk {
        let rate = CanonicalAudio.sampleRateInt
        return MeetingChunk(start: start * rate, overlap: overlap * rate, tail: tail * rate,
                            samples: [Float](repeating: 0, count: length * rate))
    }

    private func result(_ words: [(String, Double, Double)]) -> ASRResult {
        ASRResult(text: "", words: words.map { MeetingFixtures.word($0.0, $0.1, $0.2) }, meanConfidence: 1)
    }

    @Test func commitsEverySentenceAtAPauseEvenWhenTheLastOneLacksPunctuation() {
        var track = MeetingTrackTranscript(source: .systemAudio)
        let output = track.accept(result([
            ("先", 1, 1.1), ("走。", 1.2, 1.4), ("Two", 1.5, 1.6), ("Three", 2.2, 2.5),
        ]), chunk: chunk(0, 6))
        #expect(output.map(\.text) == ["先走。", "Two", "Three"])
        #expect(track.finish().isEmpty)
    }

    @Test func hardCutPublishesOnlyClosedSentencesBeforeSeam() {
        var track = MeetingTrackTranscript(source: .microphone)
        let left = track.accept(result([
            ("Settled.", 1, 5), ("Maybe", 11.8, 12.2), ("we", 12.4, 12.6), ("shi", 13.9, 14),
        ]), chunk: chunk(0, 14, tail: 2))
        #expect(left.map(\.text) == ["Settled."])
        let right = track.accept(result([
            ("we", 0.5, 0.7), ("ship", 1.8, 2.2), ("Friday.", 2.3, 2.6),
        ]), chunk: chunk(12, 6, overlap: 2))
        #expect(right.map(\.text) == ["Maybe we", "ship Friday."])
        #expect(right.flatMap(\.words).map(\.text) == ["Maybe", "we", "ship", "Friday."])
    }

    @Test func hardCutWithoutAnAnchorStripsRepeatedPrefixButKeepsOneWordRepeats() {
        var track = MeetingTrackTranscript(source: .systemAudio)
        let left = track.accept(result([("ship", 12.1, 12.4), ("today", 12.6, 12.99)]), chunk: chunk(0, 14, tail: 2))
        #expect(left.isEmpty)
        let right = track.accept(result([("Ship", 1.05, 1.2), ("today", 1.4, 1.6), ("please.", 1.55, 2)]),
                                 chunk: chunk(12, 5, overlap: 2))
        #expect(right.map(\.text) == ["ship today please."])
        #expect(MeetingSeam.repeatedPrefix(["ship", "it"], ["it", "works"]) == 0)
    }

    @Test func noSentenceLengthCapAndPauseMeasuresFarthestEnd() {
        let words = [MeetingFixtures.word("first", 0, 1), MeetingFixtures.word("overlap", 0.2, 0.3)]
            + (1...90).map { index in MeetingFixtures.word("word", Double(index) * 0.4 + 0.6, Double(index) * 0.4 + 0.95) }
        #expect(SegmentBuilder.sentenceGroups(words) == [0..<words.count])
    }
}

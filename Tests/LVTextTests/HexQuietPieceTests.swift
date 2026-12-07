import LVCore
import LVText
import Testing

// Hex fdc7ac8 transcription/subtitle_credits.rs and engine/pause_chunks.rs.
struct HexQuietPieceTests {
    @Test(arguments: [" Thank you.", "Okay.", "thanks for watching!", "oK", "Bye bye."])
    func dropsStockPhraseOnlyWhenUnheard(text: String) {
        let decoded = ASRResult(text: text, words: [TimedWord(text: text, start: 0, end: 1, confidence: 0.8)],
                                meanConfidence: 0.8)
        #expect(QuietPieceTranscript.filter(decoded, unheard: true) == .silence)
        #expect(QuietPieceTranscript.filter(decoded, unheard: false) == decoded)
    }

    @Test(arguments: ["", "Okay, let's go.", "Toplantı yarın. Thank you.", "they can't be"])
    func leavesSoftSpeechAndLongerTranscripts(text: String) {
        #expect(!QuietPieceTranscript.shouldDrop(text, unheard: true))
    }
}

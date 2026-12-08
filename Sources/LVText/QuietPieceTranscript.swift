import Foundation
import LVCore

/// Hex transcription/subtitle_credits.rs and engine/pause_chunks.rs (#3575).
public enum QuietPieceTranscript {
    private static let phrases: Set<[String]> = Set([
        "Thank you", "Thank you very much", "Thank you so much", "Thank you for watching",
        "Thanks for watching", "Thanks", "Okay", "OK", "Bye", "Bye bye", "You",
    ].map(tokens))

    private static func tokens(_ text: String) -> [String] {
        let folded = text.lowercased().unicodeScalars.filter { !(0x0300...0x036f).contains($0.value) }
        return folded.split(whereSeparator: { !$0.isVocabularyAlphanumeric }).map {
            String(String.UnicodeScalarView($0)).replacingOccurrences(of: "ı", with: "i")
        }
    }

    public static func shouldDrop(_ text: String, unheard: Bool) -> Bool {
        unheard && phrases.contains(tokens(text))
    }

    public static func filter(_ result: ASRResult, unheard: Bool) -> ASRResult {
        shouldDrop(result.text, unheard: unheard) ? .silence : result
    }
}

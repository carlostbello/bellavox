import Foundation

/// Repairs casing and dangling periods at a pause seam. Ported from Hex’s
/// src/transcription/engine/pause_casing.rs.
public enum PauseCasing {
    private static let properNouns: Set<String> = [
        "amazon", "android", "anthropic", "apple", "april", "arabic", "august", "british", "chinese",
        "cloudflare", "css", "december", "dutch", "elixir", "english", "february", "figma", "french", "friday",
        "german", "github", "gitlab", "greek", "haskell", "hebrew", "hex", "hindi", "html", "india", "iphone",
        "italian", "italy", "january", "japanese", "java", "javascript", "july", "june", "korean", "kotlin",
        "latin", "linux", "london", "macos", "march", "may", "microsoft", "monday", "november", "october",
        "openai", "paris", "php", "polish", "portuguese", "python", "ruby", "russian", "rust", "saturday",
        "scala", "september", "slack", "spanish", "sql", "sunday", "swedish", "swift", "thai", "thursday",
        "tokyo", "tuesday", "turkish", "typescript", "vercel", "vietnamese", "vue", "wednesday",
    ]

    private static let danglingWords: Set<String> = [
        "a", "about", "actually", "against", "almost", "although", "among", "an", "and", "any", "anyway",
        "are", "at", "automatically", "basically", "be", "because", "been", "being", "between", "but", "by",
        "can", "certainly", "cleanly", "clearly", "completely", "could", "definitely", "did", "directly", "do",
        "does", "during", "easily", "especially", "every", "exactly", "for", "from", "fully", "generally",
        "get", "got", "had", "has", "have", "her", "his", "however", "if", "in", "into", "is", "its", "keep",
        "let", "literally", "make", "may", "might", "mostly", "must", "my", "nearly", "need", "nor",
        "obviously", "of", "on", "onto", "or", "our", "particularly", "partly", "probably", "properly", "put",
        "quickly", "rarely", "really", "shall", "should", "simply", "since", "some", "store", "surely", "than",
        "the", "their", "though", "through", "to", "toward", "towards", "truly", "try", "unless", "until",
        "use", "usually", "want", "was", "were", "whether", "which", "while", "will", "with", "without",
        "would",
    ]

    private static let sentenceOpeners: Set<String> = [
        "actually", "again", "alright", "also", "and", "anyway", "but", "finally", "first", "he", "here",
        "hey", "hi", "how", "however", "i", "if", "in", "it", "just", "lastly", "let's", "maybe", "meanwhile",
        "next", "no", "now", "oh", "ok", "okay", "or", "otherwise", "so", "somehow", "still", "suddenly",
        "then", "there", "therefore", "these", "they", "this", "those", "thus", "today", "tomorrow", "wait",
        "we", "well", "what", "when", "where", "whether", "which", "why", "yeah", "yes", "yesterday", "yet",
        "you",
    ]

    public static func join(previous: inout String, next: String, terms: [String] = []) -> String {
        stripDanglingPeriod(&previous, next: next)
        guard !endsSentence(previous),
              let index = next.firstIndex(where: \.isLetter),
              let ascii = next[index].asciiValue, (65...90).contains(ascii) else { return next }
        let word = leadingWord(next[index...])
        guard !keepsCapital(word, terms: terms) else { return next }
        return next[..<index] + next[index].lowercased() + next[next.index(after: index)...]
    }

    private static func stripDanglingPeriod(_ previous: inout String, next: String) {
        let trimmed = previous.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix("."), !trimmed.hasSuffix("..") else { return }
        let stem = trimmed.dropLast()
        let trailing = String(stem.reversed().prefix(while: \.isLetter).reversed()).lowercased()
        let opener = next.firstIndex(where: \.isLetter).map { leadingWord(next[$0...]) } ?? ""
        guard danglingWords.contains(trailing), !sentenceOpeners.contains(normalized(opener)) else { return }
        previous = stem.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func endsSentence(_ text: String) -> Bool {
        let withoutSpaces = text.trimmingCharacters(in: .whitespaces)
        if withoutSpaces.last?.isNewline == true { return true }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let closers = "'\"”’)]}）】」』》—"
        let last = trimmed.last(where: { !closers.contains($0) })
        return last.map { ".?!。？！…:;：；".contains($0) } ?? false
    }

    private static func leadingWord(_ text: Substring) -> Substring {
        text.prefix(while: { $0.isLetter || "'’".contains($0) })
    }

    private static func keepsCapital(_ word: Substring, terms: [String]) -> Bool {
        if word == "I" || word.hasPrefix("I'") || word.hasPrefix("I’") { return true }
        if word.filter(\.isUppercase).count >= 2 { return true }
        let lower = normalized(word)
        return properNouns.contains(lower) || terms.contains { term in
            term.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).first.map(normalized) == lower
        }
    }

    private static func normalized(_ word: Substring) -> String {
        word.lowercased().replacingOccurrences(of: "’", with: "'")
    }
}

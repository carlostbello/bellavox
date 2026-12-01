import Foundation

/// Context-aware removal of spoken fillers.
///
/// - Hesitations (`um`, `uh`, `uh-huh`, `er`, `erm`, `ah`, `hmm`, ...) are always removed.
/// - Discourse fillers are removed only where they are clearly parenthetical:
///   `you know` / `I mean` / `like` / `basically` / `actually` when set off by punctuation
///   (or the start/end of the dictation) on both sides, and `sort of` / `kind of` when used as a
///   hedge after a pronoun, verb or adverb ("it's kind of big"), never after a determiner
///   ("what kind of car", "this sort of thing").
///
/// Commas that only delimited a removed filler are dropped, a terminal mark it carried moves to
/// the previous word, and a capital it carried at a sentence start moves to the next word.
public enum FillerWords {
    public enum Mode: Sendable, Equatable {
        /// Hesitations only (`.casual`).
        case hesitationsOnly
        /// Hesitations and discourse fillers (`.polished`, `.notes`).
        case full
    }

    public static func remove(from text: String, mode: Mode = .full) -> String {
        TextPieces.render(TextPieces.tidy(remove(TextPieces.tokenize(text), mode: mode)))
    }

    // MARK: - Vocabulary

    static let hesitations: Set<String> = [
        "um", "umm", "ummm", "uh", "uhh", "uhhh", "uh-huh", "uh-uh", "er", "err", "erm", "ah", "ahh",
        "hmm", "hmmm", "hm", "mm", "mmm", "uhm", "eh",
    ]
    static let hesitationPhrases: [[String]] = [["uh", "huh"], ["mm", "hmm"]]

    /// Removed only when delimited on both sides.
    static let parentheticalPhrases: [[String]] = [
        ["you", "know"], ["i", "mean"], ["like"], ["basically"], ["actually"], ["you", "see"],
    ]

    /// Parentheticals that turn a statement into a question when they end it.
    static let tagQuestions: Set<[String]> = [["you", "know"], ["you", "see"], ["i", "mean"], ["like"]]

    /// Hedges removed after a hedge-friendly previous word (or when delimited).
    static let hedgePhrases: [[String]] = [["sort", "of"], ["kind", "of"], ["kinda"], ["sorta"]]

    /// Previous words after which `sort of` / `kind of` is a hedge rather than a noun phrase.
    static let hedgeContext: Set<String> = [
        "i", "we", "you", "they", "he", "she", "it", "i'm", "we're", "you're", "they're", "he's", "she's",
        "it's", "that's", "is", "was", "were", "are", "am", "be", "been", "being", "just", "really",
        "also", "still", "feel", "feels", "felt", "look", "looks", "looked", "seem", "seems", "seemed",
        "sound", "sounds", "sounded", "get", "gets", "got", "getting", "was", "kinda", "pretty", "so",
        "i've", "we've", "they've", "it'd", "i'd", "we'd", "would", "could", "should", "might", "will",
        "can", "do", "did", "does", "don't", "didn't", "doesn't", "then", "and", "but",
    ]

    /// Single words that, followed by a comma at a sentence start, introduce a clause. A comma after
    /// them survives the removal of a filler that follows.
    static func isIntroductoryWord(_ out: [Piece], commaIndex: Int) -> Bool {
        let wordIndex = commaIndex - 1
        guard wordIndex >= 0, out[wordIndex].isWord else { return false }
        return TextPieces.isSentenceStart(out, at: wordIndex)
    }

    // MARK: - Removal

    static func remove(_ input: [Piece], mode: Mode) -> [Piece] {
        var out: [Piece] = []
        var pendingCapital = false
        var i = 0
        while i < input.count {
            guard input[i].isWord, let end = fillerEnd(input, at: i, out: out, mode: mode) else {
                var piece = input[i]
                if pendingCapital {
                    if piece.isWord {
                        piece.text = TextPieces.capitalized(piece.text)
                        pendingCapital = false
                    } else if piece.isNewline || piece.isTerminal {
                        pendingCapital = false
                    }
                }
                out.append(piece)
                i += 1
                continue
            }
            if TextPieces.isSentenceStart(out, at: out.count), input[i].text.first?.isUppercase == true {
                pendingCapital = true
            }
            var next = end
            let prevIsComma = out.last?.isComma == true
            let prevIsStart = out.isEmpty || out.last!.isNewline || out.last!.kind == .bullet || out.last!.isTerminal
            if next < input.count, input[next].isComma {
                // The comma after the filler belonged to it.
                next += 1
                if prevIsComma, !isIntroductoryWord(out, commaIndex: out.count - 1) { out.removeLast() }
            } else if next < input.count, input[next].isTerminal {
                if prevIsComma {
                    out.removeLast()
                    // A removed tag question ("..., you know?") leaves a statement.
                    if input[next].text == "?", tagQuestions.contains(input[i..<end].map(\.key)) {
                        out.append(.closing("."))
                        next += 1
                    }
                } else if prevIsStart {
                    next += 1 // "Done. Um. Next" -> "Done. Next"
                }
            } else if prevIsComma, next >= input.count || input[next].isWord {
                if !isIntroductoryWord(out, commaIndex: out.count - 1) { out.removeLast() }
            }
            // Drop brackets left empty by the filler, e.g. "(um)".
            if next < input.count, input[next].text == ")", out.last?.text == "(" {
                out.removeLast()
                next += 1
            }
            i = next
        }
        return out
    }

    /// If a filler starts at `input[index]`, the index just past it.
    static func fillerEnd(_ input: [Piece], at index: Int, out: [Piece], mode: Mode) -> Int? {
        for phrase in hesitationPhrases {
            if let end = TextPieces.matchWords(input, at: index, keys: phrase) { return end }
        }
        if hesitations.contains(input[index].key) { return index + 1 }
        guard mode == .full else { return nil }

        let prevBoundary = isLeftBoundary(out)
        for phrase in parentheticalPhrases {
            guard let end = TextPieces.matchWords(input, at: index, keys: phrase) else { continue }
            if prevBoundary && isRightBoundary(input, at: end) {
                // "I mean." / "Like." alone is content, not a filler.
                if out.isEmpty && (end >= input.count || input[end].isTerminal) && !(end < input.count && input[end].isComma) {
                    return nil
                }
                return end
            }
        }
        for phrase in hedgePhrases {
            guard let end = TextPieces.matchWords(input, at: index, keys: phrase) else { continue }
            guard end < input.count, input[end].isWord else { continue }
            if let prev = out.last, prev.isWord, hedgeContext.contains(prev.key) { return end }
            if prevBoundary && out.last?.isComma == true && isRightBoundary(input, at: end) { return end }
        }
        return nil
    }

    static func isLeftBoundary(_ out: [Piece]) -> Bool {
        guard let last = out.last else { return true }
        return last.isNewline || last.kind == .bullet || last.isComma || last.isTerminal || last.isDash
            || last.text == ";" || last.text == ":" || last.text == "("
    }

    static func isRightBoundary(_ input: [Piece], at index: Int) -> Bool {
        guard index < input.count else { return true }
        let p = input[index]
        return p.isNewline || p.isComma || p.isTerminal || p.isDash || p.text == ";" || p.text == ":" || p.text == ")"
    }
}

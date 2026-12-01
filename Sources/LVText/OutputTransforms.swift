import Foundation

/// Output transforms that act on the whole dictation: stop phrase, clipboard phrase and
/// signature line. All are pure; phrases match whole words, case-insensitively.
public enum OutputTransforms {
    // MARK: - Stop phrase

    /// Removes `phrase` when it ends the dictation ("Send it now. Over and out." -> "Send it now.").
    /// Recognizer punctuation around the phrase is ignored; a comma left dangling is dropped.
    public static func trimStopPhrase(_ text: String, phrase: String) -> String {
        let keys = TextPieces.phraseKeys(phrase)
        guard !keys.isEmpty else { return text }
        let pieces = TextPieces.tokenize(text)
        guard let trimmed = trimStopPhrase(pieces, keys: keys) else { return text }
        return TextPieces.render(trimmed)
    }

    /// The pieces without the trailing stop phrase, or `nil` when it does not end the dictation.
    static func trimStopPhrase(_ pieces: [Piece], keys: [String]) -> [Piece]? {
        var end = pieces.count
        while end > 0, pieces[end - 1].kind == .punct, pieces[end - 1].glueLeft { end -= 1 }
        var j = end - 1
        for key in keys.reversed() {
            while j >= 0, pieces[j].isComma { j -= 1 }
            guard j >= 0, pieces[j].isWord, pieces[j].key == key else { return nil }
            j -= 1
        }
        var out = Array(pieces[..<(j + 1)])
        while let last = out.last, last.isComma || last.isDash || last.text == ";" || last.text == ":" || last.isNewline || last.kind == .bullet {
            out.removeLast()
        }
        return out
    }

    // MARK: - Clipboard phrase

    /// Whether `phrase` occurs in `text` as whole words.
    public static func containsPhrase(_ text: String, phrase: String) -> Bool {
        let keys = TextPieces.phraseKeys(phrase)
        guard !keys.isEmpty else { return false }
        let pieces = TextPieces.tokenize(text)
        return pieces.indices.contains { TextPieces.matchWords(pieces, at: $0, keys: keys) != nil }
    }

    /// Replaces each occurrence of `phrase` with `clipboard`, verbatim. With no clipboard text
    /// the phrase is left in place so the speaker can see nothing was pasted.
    public static func substituteClipboard(_ text: String, phrase: String, clipboard: String?) -> String {
        var spans = ProtectedSpans()
        let replaced = substituteClipboard(text, phrase: phrase, clipboard: clipboard, spans: &spans)
        return spans.restore(replaced)
    }

    /// Substitutes a protected placeholder, so later stages never rewrite clipboard text.
    static func substituteClipboard(_ text: String, phrase: String, clipboard: String?, spans: inout ProtectedSpans) -> String {
        let keys = TextPieces.phraseKeys(phrase)
        guard !keys.isEmpty, let clipboard, !clipboard.isEmpty else { return text }
        let pieces = TextPieces.tokenize(text)
        var out: [Piece] = []
        var i = 0
        var changed = false
        while i < pieces.count {
            if let end = TextPieces.matchWords(pieces, at: i, keys: keys) {
                let token = spans.token(for: clipboard, kind: .clipboard)
                out.append(.word(token, glueLeft: pieces[i].glueLeft, glueRight: pieces[end - 1].glueRight))
                i = end
                changed = true
            } else {
                out.append(pieces[i])
                i += 1
            }
        }
        return changed ? TextPieces.render(out) : text
    }

    // MARK: - Signature line

    /// Appends `signature` as its own paragraph. Blank signatures and empty dictations are left alone,
    /// and a dictation that already ends with the signature is not signed twice.
    public static func appendSignature(_ text: String, signature: String?) -> String {
        let sig = (signature ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sig.isEmpty, !body.isEmpty else { return text }
        if body.hasSuffix(sig) { return text }
        return body + "\n\n" + sig
    }
}

/// Placeholders for text no stage may rewrite (clipboard contents, dictionary replacements).
/// Each span becomes one Supplementary Private Use Area-B character, which no stage treats as a
/// letter, digit, punctuation or whitespace.
struct ProtectedSpans {
    enum Kind { case clipboard, vocabulary }
    static let base: UInt32 = 0x100000
    private(set) var values: [(text: String, kind: Kind)] = []

    mutating func token(for text: String, kind: Kind) -> String {
        guard values.count < 0xFFFD, let scalar = Unicode.Scalar(Self.base + UInt32(values.count)) else { return text }
        values.append((text, kind))
        return String(Character(scalar))
    }

    func value(of scalar: Unicode.Scalar) -> (text: String, kind: Kind)? {
        guard scalar.value >= Self.base else { return nil }
        let index = Int(scalar.value - Self.base)
        return index < values.count ? values[index] : nil
    }

    func restore(_ text: String) -> String {
        guard !values.isEmpty else { return text }
        var out = ""
        for scalar in text.unicodeScalars {
            if let value = value(of: scalar) {
                out += value.text
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// The last visible character a piece will contribute once restored.
    func lastCharacter(of text: String) -> (Character?, Kind?) {
        guard let scalar = text.unicodeScalars.last else { return (nil, nil) }
        if let value = value(of: scalar) { return (value.text.last, value.kind) }
        return (text.last, nil)
    }
}

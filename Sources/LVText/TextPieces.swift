import Foundation

/// One unit of a dictation as the output stages see it: a word, an attached punctuation mark,
/// a line break or a list bullet. Spacing is carried by the piece, so stages can remove or insert
/// pieces without hand-editing whitespace; `TextPieces.render` produces the final string.
struct Piece: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case word
        case punct
        case newline
        case bullet
    }

    var text: String
    var kind: Kind
    /// No space before this piece.
    var glueLeft: Bool
    /// No space after this piece.
    var glueRight: Bool

    static func word(_ text: String, glueLeft: Bool = false, glueRight: Bool = false) -> Piece {
        Piece(text: text, kind: .word, glueLeft: glueLeft, glueRight: glueRight)
    }

    /// Closing or terminal punctuation: attaches to the previous piece.
    static func closing(_ text: String) -> Piece { Piece(text: text, kind: .punct, glueLeft: true, glueRight: false) }
    /// Opening punctuation: attaches to the next piece.
    static func opening(_ text: String) -> Piece { Piece(text: text, kind: .punct, glueLeft: false, glueRight: true) }
    /// Joining punctuation (hyphen, slash): no space on either side.
    static func joining(_ text: String) -> Piece { Piece(text: text, kind: .punct, glueLeft: true, glueRight: true) }
    /// Free-standing punctuation (spaced dash, ampersand).
    static func spaced(_ text: String) -> Piece { Piece(text: text, kind: .punct, glueLeft: false, glueRight: false) }
    static let newline = Piece(text: "\n", kind: .newline, glueLeft: true, glueRight: true)
    static let bullet = Piece(text: "-", kind: .bullet, glueLeft: true, glueRight: false)

    var isWord: Bool { kind == .word }
    var isNewline: Bool { kind == .newline }
    /// `.` `?` `!` `…` and `...`
    var isTerminal: Bool { kind == .punct && TextPieces.terminalMarks.contains(text) }
    var isComma: Bool { kind == .punct && text == "," }
    var isDash: Bool { kind == .punct && TextPieces.dashMarks.contains(text) }

    /// Lowercased word text with curly apostrophes folded, for matching.
    var key: String {
        text.lowercased().replacingOccurrences(of: "’", with: "'")
    }
}

enum TextPieces {
    static let terminalMarks: Set<String> = [".", "?", "!", "…", "..."]
    static let dashMarks: Set<String> = ["-", "--", "—", "–"]
    static let openingChars: Set<Character> = ["(", "[", "{", "“", "‘", "«"]
    static let closingChars: Set<Character> = [")", "]", "}", "”", "’", "»", ".", ",", ";", ":", "!", "?", "…"]
    /// Straight quotes open when leading and close when trailing.
    static let ambiguousQuotes: Set<Character> = ["\"", "'"]

    /// Abbreviations whose trailing period does not end a sentence.
    static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc", "inc", "ltd", "co", "e.g", "i.e", "approx", "no",
    ]

    // MARK: - Tokenize

    static func tokenize(_ text: String) -> [Piece] {
        var pieces: [Piece] = []
        var chunk = ""
        var pendingNewlines = 0
        func flushChunk() {
            guard !chunk.isEmpty else { return }
            if pendingNewlines > 0, !pieces.isEmpty {
                for _ in 0..<min(pendingNewlines, 2) { pieces.append(.newline) }
            }
            pendingNewlines = 0
            pieces.append(contentsOf: split(chunk))
            chunk = ""
        }
        for ch in text {
            if ch.isNewline {
                flushChunk()
                pendingNewlines += 1
            } else if ch.isWhitespace {
                flushChunk()
            } else {
                chunk.append(ch)
            }
        }
        flushChunk()
        return pieces
    }

    /// Splits one whitespace-free chunk into leading punctuation, a word and trailing punctuation.
    static func split(_ chunk: String) -> [Piece] {
        let chars = Array(chunk)
        if chars.allSatisfy({ $0 == "-" || $0 == "—" || $0 == "–" }) {
            return [.spaced(chunk)]
        }
        var start = 0
        var end = chars.count
        var leading: [Piece] = []
        while start < end {
            let c = chars[start]
            if openingChars.contains(c) || ambiguousQuotes.contains(c) {
                leading.append(.opening(String(c)))
            } else if closingChars.contains(c) {
                leading.append(.closing(String(c)))
            } else {
                break
            }
            start += 1
        }
        var trailing: [Piece] = []
        while end > start {
            let c = chars[end - 1]
            if closingChars.contains(c) || ambiguousQuotes.contains(c) {
                trailing.insert(.closing(String(c)), at: 0)
            } else if openingChars.contains(c) {
                trailing.insert(.opening(String(c)), at: 0)
            } else {
                break
            }
            end -= 1
        }
        var out = mergeDots(leading)
        if start < end { out.append(.word(String(chars[start..<end]))) }
        out.append(contentsOf: mergeDots(trailing))
        return out
    }

    /// Runs of two or more `.` become one `...` piece.
    static func mergeDots(_ pieces: [Piece]) -> [Piece] {
        var out: [Piece] = []
        for p in pieces {
            if p.kind == .punct, p.text == ".", let last = out.last, last.kind == .punct, last.text == "." || last.text == "..." {
                out[out.count - 1] = .closing("...")
            } else {
                out.append(p)
            }
        }
        return out
    }

    // MARK: - Render

    static func render(_ pieces: [Piece]) -> String {
        var out = ""
        var previous: Piece?
        for piece in pieces {
            if piece.isNewline {
                while out.last == " " { out.removeLast() }
                if !out.isEmpty { out.append("\n") }
                previous = piece
                continue
            }
            if let prev = previous, !out.isEmpty, !out.hasSuffix("\n"), !prev.glueRight, !piece.glueLeft {
                out.append(" ")
            }
            out.append(piece.text)
            previous = piece
        }
        while let last = out.last, last == " " || last == "\n" { out.removeLast() }
        return out
    }

    // MARK: - Queries

    /// True when the piece at `index` starts a sentence: start of text, after a newline or bullet,
    /// or after terminal punctuation that is not an abbreviation's period.
    static func isSentenceStart(_ pieces: [Piece], at index: Int) -> Bool {
        var i = index - 1
        // Skip opening punctuation such as `(` or a quote.
        while i >= 0, pieces[i].kind == .punct, pieces[i].glueRight, !pieces[i].glueLeft { i -= 1 }
        guard i >= 0 else { return true }
        let p = pieces[i]
        if p.isNewline || p.kind == .bullet { return true }
        if p.isTerminal {
            if p.text == ".", i > 0, pieces[i - 1].isWord {
                let k = pieces[i - 1].key
                if abbreviations.contains(k) || (k.count == 1 && k.first?.isLetter == true) { return false }
            }
            return true
        }
        return false
    }

    /// A word is "plain lowercase" when it has a letter and no uppercase letters.
    static func isPlainLowercase(_ text: String) -> Bool {
        text.contains(where: { $0.isLetter }) && !text.contains(where: { $0.isUppercase })
    }

    /// Uppercases the first letter of an all-lowercase word; anything else is returned unchanged.
    static func capitalized(_ text: String) -> String {
        guard let first = text.first, first.isLetter, isPlainLowercase(text) else { return text }
        return String(first).uppercased() + text.dropFirst()
    }

    /// Lowercases a word that is capitalized only at its first letter.
    static func decapitalized(_ text: String) -> String {
        guard let first = text.first, first.isUppercase else { return text }
        let rest = text.dropFirst()
        guard !rest.contains(where: { $0.isUppercase }) else { return text }
        return String(first).lowercased() + rest
    }

    /// Lowercased words of a phrase, for multi-word matching.
    static func phraseKeys(_ phrase: String) -> [String] {
        tokenize(phrase).filter(\.isWord).map(\.key)
    }

    /// Whether `pieces[index...]` begins with the words `keys` (case-insensitive), allowing only
    /// commas between them. Returns the index after the last matched word.
    static func matchWords(_ pieces: [Piece], at index: Int, keys: [String], allowCommas: Bool = false) -> Int? {
        guard !keys.isEmpty else { return nil }
        var i = index
        for (n, key) in keys.enumerated() {
            if n > 0, allowCommas {
                while i < pieces.count, pieces[i].isComma { i += 1 }
            }
            guard i < pieces.count, pieces[i].isWord, pieces[i].key == key else { return nil }
            i += 1
        }
        return i
    }

    /// Drops stray punctuation and resolves collisions left behind by removals and commands.
    static func tidy(_ pieces: [Piece]) -> [Piece] {
        var out: [Piece] = []
        for piece in pieces {
            if piece.kind == .punct, piece.glueLeft, !piece.glueRight {
                // Closing punctuation with nothing before it on the line is dropped.
                guard let last = out.last, !last.isNewline, last.kind != .bullet else { continue }
                if last.kind == .punct, last.glueLeft, !last.glueRight, last.text != ")" && last.text != "]" && last.text != "\"" && last.text != "”" && last.text != "’" && last.text != "'" {
                    if piece.isComma && (last.isComma || last.isTerminal || last.text == ";" || last.text == ":") { continue }
                    if piece.isTerminal && (last.isComma || last.text == ";" || last.text == ":") {
                        out[out.count - 1] = piece
                        continue
                    }
                    if piece.isTerminal && last.isTerminal {
                        // Keep the more specific mark: `?`/`!` beat `.`; identical marks collapse.
                        if last.text == "." && piece.text != "." && piece.text != "..." { out[out.count - 1] = piece }
                        continue
                    }
                    if (piece.text == ";" || piece.text == ":") && (last.isComma || last.text == piece.text) {
                        out[out.count - 1] = piece
                        continue
                    }
                }
            }
            if piece.isNewline {
                // At most two consecutive line breaks; none at the start.
                if out.isEmpty { continue }
                let trailing = out.reversed().prefix(while: \.isNewline).count
                if trailing >= 2 { continue }
            }
            out.append(piece)
        }
        while let last = out.last, last.isNewline || last.kind == .bullet || (last.kind == .punct && last.glueRight && !last.glueLeft) {
            out.removeLast()
        }
        return out
    }
}

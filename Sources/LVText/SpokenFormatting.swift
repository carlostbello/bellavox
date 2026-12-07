import Foundation

/// Converts spoken formatting commands and symbol names into text: "new line" -> `\n`,
/// "comma" -> `,`, "open paren" -> `(`, "at sign" -> `@`, "bullet point" -> `\n- `, ...
///
/// Commands are matched as whole words, longest first. A command preceded by a determiner
/// ("a comma", "the new line") or in a known non-command context ("the trial period ends") is
/// left as words. Punctuation the recognizer already attached around a command
/// ("Hello, comma, how") is replaced by the command's symbol, and the word after a command that
/// ends a sentence or line is capitalized.
public enum SpokenFormatting {
    public static func apply(_ text: String) -> String {
        let input = TextPieces.tokenize(text)
        let formatted = apply(input)
        return formatted == input ? text : TextPieces.render(TextPieces.tidy(formatted))
    }

    // MARK: - Commands

    enum Output: Equatable {
        /// Pieces to emit. `endsSentence` capitalizes the next word.
        case pieces([Piece], endsSentence: Bool)
        case lineBreaks(Int, preservesCase: Bool = false)
        case bullet
    }

    struct Command {
        let words: [String]
        let output: Output
        /// Previous words that make this a plain word rather than a command.
        let blockedAfter: Set<String>
        /// Next words that make this a plain word rather than a command.
        let blockedBefore: Set<String>
        let spanish: Bool

        init(_ phrase: String, _ output: Output, blockedAfter: Set<String> = [], blockedBefore: Set<String> = [], spanish: Bool = false) {
            self.words = phrase.split(separator: " ").map(String.init)
            self.output = output
            self.blockedAfter = blockedAfter
            self.blockedBefore = blockedBefore
            self.spanish = spanish
        }

        func end(in input: [Piece], at start: Int) -> Int? {
            guard spanish else { return TextPieces.matchWords(input, at: start, keys: words) }
            let end = start + words.count
            guard end <= input.count,
                  zip(input[start..<end], words).allSatisfy({ piece, word in
                      piece.isWord && piece.key.folding(options: .diacriticInsensitive, locale: nil) == word
                  }) else { return nil }
            return end
        }

        /// Whether this command is itself a sentence mark that replaces recognizer punctuation on
        /// its left (", comma" -> ","). Symbol commands such as "dot com" do not.
        var replacesLeftPunctuation: Bool {
            guard case .pieces(let pieces, _) = output, let first = pieces.first, pieces.count == 1 else { return false }
            return SpokenFormatting.isReplaceableMark(first)
        }

        /// Whether recognizer punctuation right after the command is superseded by it.
        var replacesRightPunctuation: Bool {
            switch output {
            case .lineBreaks, .bullet: return true
            case .pieces: return replacesLeftPunctuation
            }
        }
    }

    static let determiners: Set<String> = [
        "a", "an", "the", "this", "that", "these", "those", "each", "every", "any", "no", "my", "your",
        "his", "her", "our", "their", "its", "another", "same",
    ]

    static let periodContext: Set<String> = [
        "trial", "grace", "waiting", "time", "billing", "reporting", "cooling", "probation", "probationary",
        "transition", "transitional", "holiday", "introductory", "test", "free", "notice", "rest", "payment",
        "warranty", "school", "class", "lunch", "study", "sample", "tax", "review", "honeymoon", "incubation",
        "first", "second", "third", "fourth", "last", "final", "current", "next", "previous", "early", "late",
        "golden", "extended", "short", "long", "fiscal", "accounting", "evaluation",
    ]
    static let periodFollowers: Set<String> = [
        "of", "ends", "ended", "ending", "starts", "started", "begins", "began", "lasts", "lasted", "is", "was",
        "will", "where", "when", "during", "has", "had",
    ]

    static func closing(_ s: String, endsSentence: Bool = false) -> Output { .pieces([.closing(s)], endsSentence: endsSentence) }

    static let commands: [Command] = {
        var list: [Command] = [
            Command("new paragraph", .lineBreaks(2)),
            Command("next paragraph", .lineBreaks(2)),
            Command("new line", .lineBreaks(1), blockedBefore: ["of", "up"]),
            Command("newline", .lineBreaks(1)),
            Command("next line", .lineBreaks(1)),
            Command("line break", .lineBreaks(1)),
            Command("bullet point", .bullet, blockedBefore: ["of", "list", "lists"]),
            Command("new bullet", .bullet),
            Command("next bullet", .bullet),

            Command("period", closing(".", endsSentence: true), blockedAfter: periodContext, blockedBefore: periodFollowers),
            Command("full stop", closing(".", endsSentence: true)),
            Command("question mark", closing("?", endsSentence: true)),
            Command("exclamation mark", closing("!", endsSentence: true)),
            Command("exclamation point", closing("!", endsSentence: true)),
            Command("comma", closing(","), blockedBefore: ["splice", "splices"]),
            Command("semicolon", closing(";")),
            Command("semi colon", closing(";")),
            Command("colon", closing(":"), blockedBefore: ["cancer", "polyps"]),
            Command("ellipsis", closing("...")),
            Command("dot dot dot", closing("...")),

            Command("open paren", .pieces([.opening("(")], endsSentence: false)),
            Command("open parenthesis", .pieces([.opening("(")], endsSentence: false)),
            Command("left paren", .pieces([.opening("(")], endsSentence: false)),
            Command("close paren", closing(")")),
            Command("close parenthesis", closing(")")),
            Command("right paren", closing(")")),
            Command("open bracket", .pieces([.opening("[")], endsSentence: false)),
            Command("close bracket", closing("]")),
            Command("open brace", .pieces([.opening("{")], endsSentence: false)),
            Command("close brace", closing("}")),
            Command("open quote", .pieces([.opening("\"")], endsSentence: false)),
            Command("close quote", closing("\"")),

            Command("em dash", .pieces([.joining("—")], endsSentence: false)),
            Command("dash", .pieces([.spaced("-")], endsSentence: false), blockedAfter: ["dot", "cam", "dash"], blockedBefore: ["board", "cam"]),
            Command("hyphen", .pieces([.joining("-")], endsSentence: false)),
            Command("forward slash", .pieces([.joining("/")], endsSentence: false)),
            Command("slash", .pieces([.joining("/")], endsSentence: false)),
            Command("backslash", .pieces([.joining("\\")], endsSentence: false)),
            Command("back slash", .pieces([.joining("\\")], endsSentence: false)),
            Command("underscore", .pieces([.joining("_")], endsSentence: false)),
            Command("at sign", .pieces([.joining("@")], endsSentence: false)),
            Command("hashtag", .pieces([.opening("#")], endsSentence: false)),
            Command("hash sign", .pieces([.opening("#")], endsSentence: false)),
            Command("pound sign", .pieces([.opening("#")], endsSentence: false)),
            Command("dollar sign", .pieces([.opening("$")], endsSentence: false)),
            Command("percent sign", closing("%")),
            Command("ampersand", .pieces([.spaced("&")], endsSentence: false)),
            Command("asterisk", .pieces([.spaced("*")], endsSentence: false)),
            Command("plus sign", .pieces([.spaced("+")], endsSentence: false)),
            Command("equals sign", .pieces([.spaced("=")], endsSentence: false)),
            Command("nuevo parrafo", .lineBreaks(2, preservesCase: true), spanish: true),
            Command("nueva linea", .lineBreaks(1, preservesCase: true), spanish: true),
            Command("salto de linea", .lineBreaks(1, preservesCase: true), spanish: true),
            Command("abrir comillas", .pieces([.opening("\"")], endsSentence: false), spanish: true),
            Command("abre comillas", .pieces([.opening("\"")], endsSentence: false), spanish: true),
            Command("cerrar comillas", closing("\""), spanish: true),
            Command("cierra comillas", closing("\""), spanish: true),
            Command("arroba", .pieces([.opening("@")], endsSentence: false), spanish: true),
            Command("guion bajo", .pieces([.joining("_")], endsSentence: false), spanish: true),
            Command("guion", .pieces([.joining("-")], endsSentence: false), spanish: true),
            Command("punto y coma", closing(";"), spanish: true),
            Command("coma", closing(","), spanish: true),
            Command("dos puntos", closing(":"), spanish: true),
            Command("dot com", closing(".com")),
            Command("dot org", closing(".org")),
            Command("dot net", closing(".net")),
        ]
        // Longest phrase first so "full stop" beats "stop" and "em dash" beats "dash".
        list.sort { $0.words.count > $1.words.count }
        return list
    }()

    /// Recognizer marks a command replaces when they sit directly before or after it.
    static func isReplaceableMark(_ p: Piece) -> Bool {
        p.kind == .punct && p.glueLeft && !p.glueRight && [",", ".", ";", ":", "?", "!", "..."].contains(p.text)
    }

    // MARK: - Apply

    static func apply(_ input: [Piece]) -> [Piece] {
        var out: [Piece] = []
        var capitalizeNext = false
        var decapitalizeNext = false
        var i = 0
        var previousCommandEnd: Int?
        var pairedClose: (start: Int, end: Int)?
        while i < input.count {
            if let close = pairedClose, i == close.start {
                if out.last?.isComma == true { out.removeLast() }
                let hasTerminal = out.last?.isTerminal == true
                out.append(.closing("\""))
                i = close.end
                if hasTerminal, i < input.count, input[i].isTerminal { i += 1 }
                pairedClose = nil
                continue
            }
            if pairedClose == nil, input[i].isWord, input[i].key == "quote",
               let close = pairedQuoteClose(input, after: i) {
                out.append(.opening("\""))
                pairedClose = close
                i += 1
                while i < close.start, [",", ".", ":"].contains(input[i].text) { i += 1 }
                continue
            }
            guard input[i].isWord, let (command, end) = match(input, at: i, out: out) else {
                var piece = input[i]
                if piece.isWord {
                    if capitalizeNext {
                        piece.text = TextPieces.capitalized(piece.text)
                    } else if decapitalizeNext, commonWords.contains(piece.key) {
                        piece.text = TextPieces.decapitalized(piece.text)
                    }
                    capitalizeNext = false
                    decapitalizeNext = false
                }
                out.append(piece)
                i += 1
                continue
            }
            var next = end
            // Recognizer punctuation right after a mark or line command is superseded by it.
            if command.replacesRightPunctuation {
                while next < input.count, isReplaceableMark(input[next]) { next += 1 }
            }

            switch command.output {
            case .pieces(let pieces, let endsSentence):
                if pieces == [.opening("\"")] {
                    while next < input.count, [",", ".", ":"].contains(input[next].text) { next += 1 }
                } else if pieces == [.closing("\"")], out.last?.isComma == true {
                    out.removeLast()
                }
                if pieces == [.closing(",")], previousCommandEnd == i,
                   let last = out.last, last.text.allSatisfy({ $0 == "," }) {
                    out[out.count - 1].text += ","
                } else {
                    if command.replacesLeftPunctuation {
                        while let last = out.last, isReplaceableMark(last) { out.removeLast() }
                    }
                    if pieces == [.joining("@")], !hasSpokenDomain(input, after: end) {
                        out.append(.opening("@"))
                    } else {
                        out.append(contentsOf: pieces)
                    }
                }
                if endsSentence {
                    capitalizeNext = true
                    decapitalizeNext = false
                } else if command.replacesLeftPunctuation {
                    // The recognizer may have capitalized a word after a mark it guessed.
                    decapitalizeNext = !capitalizeNext
                }
            case .lineBreaks(let count, let preservesCase):
                let followsBreak = out.last?.isNewline == true
                let followsClause = out.last.map { [",", ";"].contains($0.text) } == true
                while let last = out.last, [",", ";"].contains(last.text) { out.removeLast() }
                for _ in 0..<count { out.append(.newline) }
                capitalizeNext = !preservesCase && !followsBreak && !followsClause
                decapitalizeNext = false
            case .bullet:
                // A bullet inside a sentence ends the line; the previous item keeps its text.
                while let last = out.last, last.isComma { out.removeLast() }
                if !out.isEmpty, out.last?.isNewline != true { out.append(.newline) }
                out.append(.bullet)
                capitalizeNext = true
            }
            previousCommandEnd = next
            i = next
        }
        return out
    }

    /// The longest command starting at `input[index]` that is valid in context.
    static func match(_ input: [Piece], at index: Int, out: [Piece]) -> (Command, Int)? {
        let previousWord: String? = out.last.flatMap { $0.isWord ? $0.key : nil }
        for command in commands {
            guard let end = command.end(in: input, at: index) else { continue }
            if let prev = previousWord, command.blockedAfter.contains(prev) { continue }
            if let prev = previousWord, determiners.contains(prev), !command.spanish {
                switch command.output {
                case .lineBreaks where command.words.count > 1:
                    break
                case .pieces(let pieces, _) where pieces == [.joining("_")] || command.words.last == "quote":
                    break
                case .pieces(let pieces, _) where pieces == [.closing(",")]
                    && TextPieces.matchWords(input, at: end, keys: command.words) != nil:
                    break
                default:
                    continue
                }
            }
            if end < input.count, input[end].isWord, command.blockedBefore.contains(input[end].key) { continue }
            return (command, end)
        }
        return nil
    }

    private static func hasSpokenDomain(_ input: [Piece], after index: Int) -> Bool {
        guard index < input.count, input[index].isWord else { return false }
        if input[index].text.contains(".") { return true }
        return ["com", "org", "net"].contains { suffix in
            TextPieces.matchWords(input, at: index + 1, keys: ["dot", suffix]) != nil
        }
    }

    /// A standalone "quote" must close within twelve words on the same line.
    private static func pairedQuoteClose(_ input: [Piece], after opening: Int) -> (start: Int, end: Int)? {
        var words = 0
        var lastWord: String?
        var terminal = false
        for index in input.indices.dropFirst(opening + 1) {
            let piece = input[index]
            if piece.isNewline { return nil }
            if piece.isWord {
                let key = piece.key
                if key == "unquote" { return words > 0 ? (index, index + 1) : nil }
                if let end = TextPieces.matchWords(input, at: index, keys: ["end", "quote"]) {
                    return words > 0 && lastWord != "the" ? (index, end) : nil
                }
                if terminal || key == "quote" || words == 12 { return nil }
                words += 1
                lastWord = key
            } else if piece.isTerminal {
                // A recognizer period directly after the opening command is discarded.
                if terminal { return nil }
                terminal = words > 0
            } else if terminal {
                return nil
            }
        }
        return nil
    }

    /// Function words safe to lowercase when a recognizer-guessed sentence break is replaced.
    static let commonWords: Set<String> = [
        "and", "but", "or", "so", "the", "a", "an", "how", "what", "when", "where", "why", "who", "which",
        "that", "this", "it", "it's", "we", "you", "they", "he", "she", "is", "are", "was", "were", "to",
        "of", "in", "on", "for", "with", "then", "please", "thanks", "thank", "if", "because", "not", "my",
        "your", "our", "their", "there", "here", "can", "could", "would", "should", "will", "do", "does",
    ]
}

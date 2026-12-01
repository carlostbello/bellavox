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
        TextPieces.render(TextPieces.tidy(apply(TextPieces.tokenize(text))))
    }

    // MARK: - Commands

    enum Output: Equatable {
        /// Pieces to emit. `endsSentence` capitalizes the next word.
        case pieces([Piece], endsSentence: Bool)
        case lineBreaks(Int)
        case bullet
    }

    struct Command {
        let words: [String]
        let output: Output
        /// Previous words that make this a plain word rather than a command.
        let blockedAfter: Set<String>
        /// Next words that make this a plain word rather than a command.
        let blockedBefore: Set<String>

        init(_ phrase: String, _ output: Output, blockedAfter: Set<String> = [], blockedBefore: Set<String> = []) {
            self.words = phrase.split(separator: " ").map(String.init)
            self.output = output
            self.blockedAfter = blockedAfter
            self.blockedBefore = blockedBefore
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
            Command("end quote", closing("\"")),
            Command("unquote", closing("\"")),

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
        while i < input.count {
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
                if command.replacesLeftPunctuation {
                    while let last = out.last, isReplaceableMark(last) { out.removeLast() }
                }
                out.append(contentsOf: pieces)
                if endsSentence {
                    capitalizeNext = true
                    decapitalizeNext = false
                } else if command.replacesLeftPunctuation {
                    // The recognizer may have capitalized a word after a mark it guessed.
                    decapitalizeNext = !capitalizeNext
                }
            case .lineBreaks(let count):
                for _ in 0..<count { out.append(.newline) }
                capitalizeNext = true
            case .bullet:
                // A bullet inside a sentence ends the line; the previous item keeps its text.
                while let last = out.last, last.isComma { out.removeLast() }
                if !out.isEmpty, out.last?.isNewline != true { out.append(.newline) }
                out.append(.bullet)
                capitalizeNext = true
            }
            i = next
        }
        return out
    }

    /// The longest command starting at `input[index]` that is valid in context.
    static func match(_ input: [Piece], at index: Int, out: [Piece]) -> (Command, Int)? {
        let previousWord: String? = out.last.flatMap { $0.isWord ? $0.key : nil }
        for command in commands {
            guard let end = TextPieces.matchWords(input, at: index, keys: command.words) else { continue }
            if let prev = previousWord, determiners.contains(prev) || command.blockedAfter.contains(prev) { continue }
            if end < input.count, input[end].isWord, command.blockedBefore.contains(input[end].key) { continue }
            return (command, end)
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

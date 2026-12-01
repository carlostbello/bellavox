import Foundation
import LVCore

/// The full dictation output pipeline. Pure and total, like `DeterministicRules`.
///
/// `apply` (before optional cleanup):
/// 1. collapse whitespace;
/// 2. trim a trailing stop phrase;
/// 3. substitute the clipboard phrase (protected from every later stage);
/// 4. vocabulary and per-app replacements (protected; `.verbatim` only when enabled);
/// 5. style stages:
///    - `.polished`: fillers, spoken formatting, numbers, sentence capitalization, terminal period;
///    - `.casual`: hesitations only, spoken formatting, numbers, no forced capitals or final period;
///    - `.notes`: polished, then one bullet per sentence without trailing periods;
///    - `.verbatim`: nothing.
///
/// `finalize` (after optional cleanup) appends the active rule's signature line.
public struct DictationPipeline: TextRuleApplying {
    public var numberOptions: SpokenNumbers.Options

    public init(numberOptions: SpokenNumbers.Options = SpokenNumbers.Options()) {
        self.numberOptions = numberOptions
    }

    public func apply(_ raw: String, context: RuleContext) -> String {
        let resolved = OutputRules.resolve(context)
        var text = DeterministicRules.collapseWhitespace(raw)
        guard !text.isEmpty else { return "" }

        text = OutputTransforms.trimStopPhrase(text, phrase: resolved.stopPhrase)
        guard !text.isEmpty else { return "" }

        var spans = ProtectedSpans()
        text = OutputTransforms.substituteClipboard(text, phrase: resolved.clipboardPhrase, clipboard: context.clipboardText, spans: &spans)
        if resolved.style != .verbatim || resolved.vocabularyInVerbatim {
            text = Self.protectReplacements(text, entries: resolved.replacements, spans: &spans)
        }
        guard !text.isEmpty else { return "" }
        if resolved.style == .verbatim { return spans.restore(text) }

        var pieces = TextPieces.tokenize(text)
        switch resolved.style {
        case .verbatim:
            break
        case .casual:
            if resolved.removeFillerWords { pieces = FillerWords.remove(pieces, mode: .hesitationsOnly) }
            pieces = shared(pieces, resolved)
            pieces = TextPieces.tidy(pieces)
            if let last = pieces.last, last.kind == .punct, last.text == "." { pieces.removeLast() }
        case .polished, .notes:
            if resolved.removeFillerWords { pieces = FillerWords.remove(pieces, mode: .full) }
            pieces = shared(pieces, resolved)
            pieces = Self.capitalizeSentences(pieces)
            pieces = TextPieces.tidy(pieces)
            if resolved.style == .notes {
                pieces = Self.notes(pieces)
            } else {
                pieces = Self.terminate(pieces, spans: spans)
            }
        }
        return spans.restore(TextPieces.render(pieces))
    }

    public func finalize(_ text: String, context: RuleContext) -> String {
        OutputTransforms.appendSignature(text, signature: OutputRules.resolve(context).signatureLine)
    }

    /// `apply` then `finalize`, for callers without an optional cleanup step.
    public func process(_ raw: String, context: RuleContext) -> String {
        finalize(apply(raw, context: context), context: context)
    }

    // MARK: - Stages

    private func shared(_ pieces: [Piece], _ resolved: ResolvedOutput) -> [Piece] {
        var pieces = pieces
        if resolved.spokenFormatting { pieces = SpokenFormatting.apply(pieces) }
        if resolved.spokenNumbers { pieces = SpokenNumbers.normalize(pieces, options: numberOptions) }
        return pieces
    }

    /// Replaces vocabulary matches with protected placeholders; an empty replacement deletes.
    static func protectReplacements(_ text: String, entries: [DictionaryEntry], spans: inout ProtectedSpans) -> String {
        let matches = DeterministicRules.dictionaryMatches(text, entries: entries)
        guard !matches.isEmpty else { return text }
        var out = ""
        var cursor = text.startIndex
        for match in matches {
            out.append(contentsOf: text[cursor..<match.range.lowerBound])
            if !match.replacement.isEmpty { out += spans.token(for: match.replacement, kind: .vocabulary) }
            cursor = match.range.upperBound
        }
        out.append(contentsOf: text[cursor...])
        return DeterministicRules.collapseWhitespace(out)
    }

    static let firstPersonForms: Set<String> = ["i", "i'm", "i've", "i'll", "i'd"]

    /// Capitalizes every sentence start and the pronoun "I".
    static func capitalizeSentences(_ pieces: [Piece]) -> [Piece] {
        var out = pieces
        for index in out.indices where out[index].isWord {
            if TextPieces.isSentenceStart(out, at: index) || firstPersonForms.contains(out[index].key) {
                out[index].text = TextPieces.capitalized(out[index].text)
            }
        }
        return out
    }

    /// Ends the text with a period when it ends in a letter or digit (never after clipboard text).
    static func terminate(_ pieces: [Piece], spans: ProtectedSpans) -> [Piece] {
        guard let last = pieces.last, last.isWord else { return pieces }
        let (ch, kind) = spans.lastCharacter(of: last.text)
        guard kind != .clipboard, let ch, ch.isLetter || ch.isNumber else { return pieces }
        return pieces + [.closing(".")]
    }

    /// One bullet per sentence or line; trailing periods dropped, `?` and `!` kept.
    static func notes(_ pieces: [Piece]) -> [Piece] {
        var items: [[Piece]] = []
        var current: [Piece] = []
        func flush() {
            while let last = current.last, last.kind == .punct, last.text == "." || last.isComma || last.text == ";" || last.text == ":" {
                current.removeLast()
            }
            if current.contains(where: \.isWord) { items.append(current) }
            current = []
        }
        for (index, piece) in pieces.enumerated() {
            switch piece.kind {
            case .newline, .bullet:
                flush()
            case .punct where piece.isTerminal && TextPieces.isSentenceStart(pieces, at: index + 1):
                current.append(piece)
                flush()
            default:
                current.append(piece)
            }
        }
        flush()
        var out: [Piece] = []
        for (n, item) in items.enumerated() {
            if n > 0 { out.append(.newline) }
            out.append(.bullet)
            var item = item
            if let first = item.firstIndex(where: \.isWord) {
                item[first].text = TextPieces.capitalized(item[first].text)
            }
            out.append(contentsOf: item)
        }
        return out
    }
}

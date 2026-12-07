import Foundation
import LVCore

/// Dictation corrections and style shaping before optional cleanup. The default path follows
/// Hex’s src/dictation/processor.rs and retains the recognizer’s opening case and final punctuation.
public struct DictationPipeline: TextRuleApplying {
    public var numberOptions: SpokenNumbers.Options

    public init(numberOptions: SpokenNumbers.Options = SpokenNumbers.Options()) {
        self.numberOptions = numberOptions
    }

    public func apply(_ raw: String, context: RuleContext) -> String {
        let resolved = OutputRules.resolve(context)
        var text = Self.normalizeWhitespace(raw)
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

        if resolved.removeFillerWords { text = FillerWords.remove(from: text) }
        if resolved.spokenFormatting || resolved.spokenNumbers || resolved.style == .notes {
            var pieces = TextPieces.tokenize(text)
            if resolved.spokenFormatting { pieces = SpokenFormatting.apply(pieces) }
            if resolved.spokenNumbers { pieces = SpokenNumbers.normalize(pieces, options: numberOptions) }
            pieces = TextPieces.tidy(pieces)
            if resolved.style == .notes { pieces = Self.notes(pieces) }
            text = TextPieces.render(pieces)
        }
        if resolved.style == .casual {
            text = DeterministicRules.dropTrailingPeriod(text)
        }
        if !SpokenNumbers.isNumbersOnly(text) {
            text = EnglishCasing.apply(text, protectedTerms: resolved.replacements.map(\.replacement))
        }
        return spans.restore(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func normalizeWhitespace(_ text: String) -> String {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { DeterministicRules.collapseWhitespace(String($0)) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func finalize(_ text: String, context: RuleContext) -> String {
        OutputTransforms.appendSignature(text, signature: OutputRules.resolve(context).signatureLine)
    }

    /// `apply` then `finalize`, for callers without an optional cleanup step.
    public func process(_ raw: String, context: RuleContext) -> String {
        finalize(apply(raw, context: context), context: context)
    }

    // MARK: - Stages

    /// Replaces vocabulary matches with protected placeholders; an empty replacement deletes.
    static func protectReplacements(_ text: String, entries: [DictionaryEntry], spans: inout ProtectedSpans) -> String {
        let matches = DeterministicRules.dictionaryMatches(text, entries: entries)
        guard !matches.isEmpty else { return text }
        var out = ""
        var cursor = text.startIndex
        for match in matches {
            out.append(contentsOf: text[cursor..<match.range.lowerBound])
            if !match.replacement.isEmpty { out += spans.token(for: match.replacement) }
            cursor = match.range.upperBound
        }
        out.append(contentsOf: text[cursor...])
        return normalizeWhitespace(out)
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

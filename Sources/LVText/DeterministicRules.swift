import Foundation
import LVCore

/// Deterministic text rules applied to every dictation before optional cleanup.
///
/// Order: collapse whitespace -> filler removal (optional) -> dictionary replacements ->
/// spoken formatting (optional) -> style shaping (capitalization, casual trailing period, notes
/// bullets). `.verbatim` applies whitespace and dictionary only.
/// The rules never invent sentence punctuation, never reorder words and are total: any input,
/// including empty or whitespace-only text, yields a value without trapping.
public struct DeterministicRules: TextRuleApplying {
    public init() {}

    public func apply(_ raw: String, context: RuleContext) -> String {
        let normalized = Self.collapseWhitespace(raw)
        if normalized.isEmpty { return "" }
        if context.style == .verbatim {
            return Self.applyDictionary(normalized, entries: context.dictionary).text
        }
        let withoutFillers = context.removeFillers ? Self.removeFillers(normalized) : normalized
        if withoutFillers.isEmpty { return "" }
        let replaced = Self.applyDictionary(withoutFillers, entries: context.dictionary)
        let formatted = context.spokenFormatting ? Self.applySpokenFormatting(replaced.text) : replaced.text
        if formatted.isEmpty { return "" }
        let lines = formatted.components(separatedBy: "\n")

        switch context.style {
        case .casual:
            return Self.dropTrailingPeriod(formatted)
        case .notes:
            let items = Self.noteItems(lines)
            if items.count >= 2 {
                return items.map { "- " + Self.capitalizeFirstWord($0) }.joined(separator: "\n")
            }
            fallthrough
        case .polished, .verbatim:
            // A dictionary replacement at the very start keeps the user's exact casing (e.g. "iPhone").
            return lines.enumerated().map { index, line in
                if index == 0 && replaced.startsWithReplacement { return line }
                return Self.capitalizeFirstWord(line)
            }.joined(separator: "\n")
        }
    }

    // MARK: - Fillers

    /// Standalone hesitation sounds. Words that can carry meaning ("like", "so", "ah") stay.
    static let fillerPattern = "(?<![\\p{L}\\p{N}_'’-])(?:u+m+|u+h+|uhm+|erm+|er|hmm+|mm+)(?![\\p{L}\\p{N}_'’-])"

    /// Removes fillers and the comma that belonged to them, then tidies orphaned punctuation
    /// ("So, um, I think" -> "So, I think"; "done, uh." -> "done.").
    public static func removeFillers(_ text: String) -> String {
        guard let filler = try? NSRegularExpression(pattern: fillerPattern + ",?", options: [.caseInsensitive]) else { return text }
        var out = filler.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: "")
        out = collapseWhitespace(out)
        out = replace(out, pattern: "\\s+([,.;:!?])", with: "$1")
        out = replace(out, pattern: ",+([.;:!?])", with: "$1")
        out = replace(out, pattern: ",{2,}", with: ",")
        out = replace(out, pattern: "^[,;:]\\s*", with: "")
        out = replace(out, pattern: "^[.]\\s*$", with: "")
        return collapseWhitespace(out)
    }

    // MARK: - Spoken formatting

    /// "new paragraph" -> blank line, "new line" -> line break. Punctuation the recognizer
    /// attached after the command is absorbed; punctuation before it belongs to the preceding
    /// sentence and stays. Line breaks are the only characters added.
    public static func applySpokenFormatting(_ text: String) -> String {
        let boundary = "(?<![\\p{L}\\p{N}_])"
        let end = "(?![\\p{L}\\p{N}_])"
        var out = replace(text, pattern: "[ \\t]*" + boundary + "new\\s+paragraph" + end + "[,.;:]?[ \\t]*", with: "\n\n", caseInsensitive: true)
        out = replace(out, pattern: "[ \\t]*" + boundary + "new\\s+line" + end + "[,.;:]?[ \\t]*", with: "\n", caseInsensitive: true)
        // Never more than one blank line, and no leading/trailing breaks.
        out = replace(out, pattern: "[ \\t]*\n[ \\t]*", with: "\n")
        out = replace(out, pattern: "\n{3,}", with: "\n\n")
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Styles

    /// Casual: drop one final period (keeps "...", "?" and "!").
    static func dropTrailingPeriod(_ text: String) -> String {
        guard text.hasSuffix("."), !text.hasSuffix("..") else { return text }
        return String(text.dropLast())
    }

    /// Notes: each line, and each sentence within a line, becomes one item (final period dropped).
    static func noteItems(_ lines: [String]) -> [String] {
        var items: [String] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            var current = ""
            var index = trimmed.startIndex
            while index < trimmed.endIndex {
                let ch = trimmed[index]
                current.append(ch)
                let next = trimmed.index(after: index)
                if ".!?".contains(ch), next == trimmed.endIndex || trimmed[next] == " " {
                    items.append(current)
                    current = ""
                }
                index = next
            }
            if !current.isEmpty { items.append(current) }
        }
        return items.map { dropTrailingPeriod($0.trimmingCharacters(in: .whitespaces)) }.filter { !$0.isEmpty }
    }

    static func replace(_ text: String, pattern: String, with template: String, caseInsensitive: Bool = false) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : []) else { return text }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: template)
    }

    // MARK: - Whitespace

    /// Trims and collapses every run of whitespace (including newlines) to one space.
    public static func collapseWhitespace(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var pendingSpace = false
        for ch in text {
            if ch.isWhitespace {
                if !out.isEmpty { pendingSpace = true }
                continue
            }
            if pendingSpace {
                out.append(" ")
                pendingSpace = false
            }
            out.append(ch)
        }
        return out
    }

    // MARK: - Dictionary

    struct NormalizedEntry {
        let heard: String
        let key: String
        let replacement: String
    }

    /// Normalizes, de-duplicates (case-insensitively, first wins) and sorts longest-first.
    ///
    /// Every "Misheard as" phrase (`heard`, then `aliases`) of every entry is keyed first; then each
    /// "Spell as" text is keyed to itself so its spelling and casing are enforced ("openai" ->
    /// "OpenAI"). A misheard phrase therefore always wins over another entry's spelling.
    static func normalizedEntries(_ entries: [DictionaryEntry]) -> [NormalizedEntry] {
        var seen = Set<String>()
        var indexed: [(offset: Int, entry: NormalizedEntry)] = []
        func add(_ phrase: String, replacement: String) {
            let heard = collapseWhitespace(phrase)
            guard !heard.isEmpty else { return }
            let key = heard.lowercased()
            guard seen.insert(key).inserted else { return }
            indexed.append((offset: indexed.count, entry: NormalizedEntry(heard: heard, key: key, replacement: collapseWhitespace(replacement))))
        }
        for entry in entries {
            for phrase in [entry.heard] + entry.aliases { add(phrase, replacement: entry.replacement) }
        }
        for entry in entries where entry.replacement.contains(where: { $0.isLetter || $0.isNumber }) {
            add(entry.replacement, replacement: entry.replacement)
        }
        indexed.sort { lhs, rhs in
            let l = lhs.entry.heard.count
            let r = rhs.entry.heard.count
            return l != r ? l > r : lhs.offset < rhs.offset
        }
        return indexed.map(\.entry)
    }

    /// Non-overlapping dictionary matches in `text`, in order, with their replacement text.
    /// Single pass, case-insensitive, word-bounded; all entries are matched in one alternation
    /// (longest first), so replacement text is never re-matched by another entry.
    static func dictionaryMatches(_ text: String, entries: [DictionaryEntry]) -> [(range: Range<String.Index>, replacement: String)] {
        let list = normalizedEntries(entries)
        guard !list.isEmpty else { return [] }
        let alternation = list.map { NSRegularExpression.escapedPattern(for: $0.heard) }.joined(separator: "|")
        let pattern = "(?<![\\p{L}\\p{N}_])(?:\(alternation))(?![\\p{L}\\p{N}_])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        var lookup: [String: String] = [:]
        for entry in list { lookup[entry.key] = entry.replacement }

        var result: [(range: Range<String.Index>, replacement: String)] = []
        var cursor = text.startIndex
        let matches = regex.matches(in: text, options: [], range: NSRange(text.startIndex..<text.endIndex, in: text))
        for match in matches {
            guard let range = Range(match.range, in: text), range.lowerBound >= cursor else { continue }
            // Case folding in the regex and `lowercased()` agree for ordinary text; if they ever
            // disagree the match is simply left unchanged (total, never wrong).
            guard let replacement = lookup[String(text[range]).lowercased()] else { continue }
            result.append((range, replacement))
            cursor = range.upperBound
        }
        return result
    }

    static func applyDictionary(_ text: String, entries: [DictionaryEntry]) -> (text: String, startsWithReplacement: Bool) {
        let matches = dictionaryMatches(text, entries: entries)
        guard !matches.isEmpty else { return (text, false) }
        var out = ""
        var cursor = text.startIndex
        var startsWithReplacement = false
        for match in matches {
            out.append(contentsOf: text[cursor..<match.range.lowerBound])
            out.append(contentsOf: match.replacement)
            if match.range.lowerBound == text.startIndex && !match.replacement.isEmpty { startsWithReplacement = true }
            cursor = match.range.upperBound
        }
        out.append(contentsOf: text[cursor...])
        return (collapseWhitespace(out), startsWithReplacement)
    }

    // MARK: - Capitalization

    /// Uppercases the first letter when the first word is entirely lowercase. Words with any
    /// uppercase letter (e.g. "iPhone") and text starting with a number are left alone.
    static func capitalizeFirstWord(_ text: String) -> String {
        guard let firstLetter = text.firstIndex(where: { $0.isLetter }) else { return text }
        let prefix = text[text.startIndex..<firstLetter]
        if prefix.contains(where: { $0.isNumber }) { return text }
        let wordEnd = text[firstLetter...].firstIndex(where: { !$0.isLetter && $0 != "'" && $0 != "’" }) ?? text.endIndex
        let word = text[firstLetter..<wordEnd]
        guard !word.contains(where: { $0.isUppercase }) else { return text }
        let upper = String(text[firstLetter]).uppercased()
        return String(prefix) + upper + String(text[text.index(after: firstLetter)...])
    }
}

import Foundation
import LVCore

/// Deterministic text rules applied to every dictation before optional cleanup.
///
/// Order: collapse whitespace -> dictionary replacements -> capitalize the first word.
/// The rules never invent punctuation, never reorder words and are total: any input,
/// including empty or whitespace-only text, yields a value without trapping.
public struct DeterministicRules: TextRuleApplying {
    public init() {}

    public func apply(_ raw: String, context: RuleContext) -> String {
        let normalized = Self.collapseWhitespace(raw)
        if normalized.isEmpty { return "" }
        let replaced = Self.applyDictionary(normalized, entries: context.dictionary)
        // A dictionary replacement at the very start keeps the user's exact casing (e.g. "iPhone").
        if replaced.startsWithReplacement { return replaced.text }
        return Self.capitalizeFirstWord(replaced.text)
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

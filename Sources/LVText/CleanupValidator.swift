import Foundation
import LVCore

/// Why a cleanup candidate was rejected. Raw values are non-sensitive log codes.
public enum CleanupValidationFailure: String, Sendable, Equatable, CaseIterable {
    case empty
    case lengthRatio
    case preamble
    case contentOverlap
    case newDigits
    case newURL
    case newEmail
    case codeFence
    case outerQuotes
    case dictionaryTermLost
}

/// Fail-closed validator for optional model cleanup output (neon.md §6). Any failure means the
/// caller keeps the deterministic text. Pure and total.
public enum CleanupValidator {
    public static let minLengthRatio = 0.55
    public static let maxLengthRatio = 1.45
    /// Absolute character difference always tolerated, so short phrases are not over-constrained.
    public static let lengthFloorCharacters = 24
    public static let minContentOverlap = 0.60

    /// Returns `.validationFailed` when the candidate must be rejected, `nil` when it is acceptable.
    public static func validate(candidate: String, original: String) -> CleanupSkipReason? {
        validate(candidate: candidate, original: original, dictionary: [])
    }

    public static func validate(candidate: String, original: String, dictionary: [DictionaryEntry]) -> CleanupSkipReason? {
        failure(candidate: candidate, original: original, dictionary: dictionary) == nil ? nil : .validationFailed
    }

    /// The first failing check, or `nil`.
    public static func failure(candidate: String, original: String, dictionary: [DictionaryEntry] = []) -> CleanupValidationFailure? {
        let cand = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let orig = original.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Empty.
        if cand.isEmpty { return .empty }

        // 2. Length ratio with an absolute floor.
        let c = cand.count
        let o = orig.count
        let ratio = Double(c) / Double(max(o, 1))
        let withinRatio = ratio >= minLengthRatio && ratio <= maxLengthRatio
        if !withinRatio && abs(c - o) > lengthFloorCharacters { return .lengthRatio }

        // 3. Chatty or refusal preamble that the speaker did not say.
        for phrase in preambles where startsWithPhrase(cand, phrase) && !startsWithPhrase(orig, phrase) {
            return .preamble
        }

        // 6 (checked early: cheap). Code fences and outer quotes absent from input.
        if cand.contains("```") && !orig.contains("```") { return .codeFence }
        if let first = cand.first, let last = cand.last, cand.count >= 2,
           quoteCharacters.contains(first), quoteCharacters.contains(last),
           !(orig.first.map { quoteCharacters.contains($0) } ?? false) {
            return .outerQuotes
        }

        // 5. Numeric / identifier hallucination guard.
        if !digitRuns(cand).isSubset(of: digitRuns(orig)) { return .newDigits }
        let candIDs = identifiers(cand)
        let origIDs = identifiers(orig)
        if !candIDs.urls.isSubset(of: origIDs.urls) { return .newURL }
        if !candIDs.emails.isSubset(of: origIDs.emails) { return .newEmail }

        // 4. Content-word overlap, in both directions (nothing lost, nothing invented).
        let origWords = Set(contentWords(orig))
        let candWords = Set(contentWords(cand))
        // Inputs made only of short/stop words fall back to all normalized words, so an unrelated
        // rewrite of such an input is still rejected (Neon review #15).
        let (a, b) = origWords.isEmpty ? (Set(words(orig)), Set(words(cand))) : (origWords, candWords)
        if !a.isEmpty {
            let shared = Double(a.intersection(b).count)
            let recall = shared / Double(a.count)
            let precision = b.isEmpty ? 0 : shared / Double(b.count)
            if min(recall, precision) < minContentOverlap { return .contentOverlap }
        }

        // 7. Dictionary replacement terms present in the input survive verbatim.
        for entry in dictionary {
            let term = entry.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { continue }
            if orig.contains(term) && !cand.contains(term) { return .dictionaryTermLost }
        }
        return nil
    }

    // MARK: - Helpers (internal for tests)

    static let preambles: [String] = [
        "sure", "certainly", "of course", "here is", "here's", "here are", "i cannot", "i can't",
        "i can not", "i'm sorry", "i am sorry", "sorry,", "as an ai", "i apologize", "i'm unable",
        "i am unable", "the corrected text", "corrected text", "corrected:", "okay, here", "ok, here",
    ]

    static let quoteCharacters: Set<Character> = ["\"", "'", "“", "”", "‘", "’", "«", "»", "`"]

    static let stopWords: Set<String> = [
        "the", "and", "for", "are", "but", "not", "you", "all", "any", "can", "had", "her", "was",
        "one", "our", "out", "has", "his", "how", "its", "who", "did", "get", "him", "she", "too",
        "use", "that", "this", "with", "have", "from", "they", "will", "would", "there", "their",
        "what", "about", "which", "when", "your", "then", "them", "were", "been", "also", "into",
        "just", "like", "umm", "uhh", "hmm", "erm", "mhm", "yeah", "okay", "well", "really",
        "basically", "actually", "literally",
    ]

    static func normalizedForPrefix(_ text: String) -> String {
        let lowered = text.lowercased().replacingOccurrences(of: "’", with: "'")
        return String(lowered.drop(while: { $0.isWhitespace || quoteCharacters.contains($0) || $0 == "*" }))
    }

    static func startsWithPhrase(_ text: String, _ phrase: String) -> Bool {
        let t = normalizedForPrefix(text)
        guard t.hasPrefix(phrase) else { return false }
        let rest = t.dropFirst(phrase.count)
        guard let next = rest.first else { return true }
        return !(next.isLetter || next.isNumber)
    }

    static func words(_ text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "’") })
            .map { String($0.filter { $0 != "'" && $0 != "’" }) }
            .filter { !$0.isEmpty }
    }

    static func contentWords(_ text: String) -> [String] {
        words(text).filter { word in
            (word.count >= 3 || word.contains(where: { $0.isNumber })) && !stopWords.contains(word)
        }
    }

    static func digitRuns(_ text: String) -> Set<String> {
        Set(text.split(whereSeparator: { !($0.isASCII && $0.isNumber) }).map(String.init))
    }

    static let commonTLDs: Set<String> = [
        "com", "org", "net", "io", "dev", "app", "ai", "co", "edu", "gov", "uk", "us", "de", "fr", "info", "me",
    ]

    static func identifiers(_ text: String) -> (urls: Set<String>, emails: Set<String>) {
        var urls = Set<String>()
        var emails = Set<String>()
        let trim = CharacterSet(charactersIn: ".,;:!?()[]{}<>\"'“”‘’")
        for raw in text.split(whereSeparator: { $0.isWhitespace }) {
            let token = raw.trimmingCharacters(in: trim).lowercased()
            guard !token.isEmpty else { continue }
            if let at = token.firstIndex(of: "@"), token[token.index(after: at)...].contains(".") {
                emails.insert(token)
            } else if token.contains("://") || token.hasPrefix("www.") || looksLikeDomain(token) {
                urls.insert(token)
            }
        }
        return (urls, emails)
    }

    static func looksLikeDomain(_ token: String) -> Bool {
        let host = token.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? token
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, let tld = labels.last, commonTLDs.contains(String(tld)) else { return false }
        return labels.allSatisfy { label in
            !label.isEmpty && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
        }
    }
}

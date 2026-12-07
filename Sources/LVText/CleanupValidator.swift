import Foundation
import LVCore

/// Why a cleanup candidate was rejected. Raw values are non-sensitive log codes.
public enum CleanupValidationFailure: String, Sendable, Equatable, CaseIterable {
    case empty
    case lengthRatio
    case preamble
    case contentOverlap
    case newDigits
    case negationChanged
    case addedWords
    case speakerChanged
    case newURL
    case newEmail
    case codeFence
    case outerQuotes
    case dictionaryTermLost
}

/// Conservative cleanup guard ported from Hex’s src/dictation/apple_cleanup.rs.
public enum CleanupValidator {
    private static let negations: Set<String> = [
        "not", "no", "never", "none", "nothing", "nobody", "nowhere", "neither", "nor", "cannot", "can't",
        "cant", "don't", "dont", "doesn't", "doesnt", "didn't", "didnt", "won't", "wont", "wouldn't",
        "wouldnt", "shouldn't", "shouldnt", "couldn't", "couldnt", "isn't", "isnt", "aren't", "arent",
        "wasn't", "wasnt", "weren't", "werent", "hasn't", "hasnt", "haven't", "havent", "hadn't", "hadnt",
        "mustn't", "mustnt", "needn't", "neednt", "ain't", "aint",
    ]

    private static let people: Set<String> = [
        "i", "me", "my", "mine", "myself", "you", "your", "yours", "yourself", "we", "us", "our", "ours",
        "i'm", "i've", "i'll", "i'd", "you're", "you've", "you'll", "you'd", "we're", "we've", "we'll", "we'd",
    ]

    private static let fillers: Set<String> = [
        "um", "uh", "er", "ah", "so", "well", "like",
    ]

    private static let openers: Set<String> = [
        "yes", "yeah", "yep", "no", "nope", "sure", "okay", "ok", "certainly", "absolutely", "here", "here's",
        "sorry",
    ]

    private static let preambles: Set<String> = [
        "here's the", "here is the", "cleaned transcript", "cleaned text",
    ]

    private static let selfCorrections = [
        ["no", "wait"], ["wait"], ["i", "mean"], ["actually"], ["scratch", "that"], ["sorry"], ["rather"],
    ]

    private static let pronounExpansions = [
        "i'm": ["i", "am"], "i've": ["i", "have"], "i'll": ["i", "will"], "i'd": ["i", "would"],
        "you're": ["you", "are"], "you've": ["you", "have"], "you'll": ["you", "will"], "you'd": ["you", "would"],
        "we're": ["we", "are"], "we've": ["we", "have"], "we'll": ["we", "will"], "we'd": ["we", "would"],
    ]

    public static func validate(candidate: String, original: String) -> CleanupSkipReason? {
        validate(candidate: candidate, original: original, dictionary: [])
    }

    public static func validate(candidate: String, original: String, dictionary: [DictionaryEntry]) -> CleanupSkipReason? {
        failure(candidate: candidate, original: original, dictionary: dictionary) == nil ? nil : .validationFailed
    }

    /// The first failing check, or nil when the cleanup may replace the transcript.
    public static func failure(candidate: String, original: String, dictionary: [DictionaryEntry] = []) -> CleanupValidationFailure? {
        let candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let original = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty, !candidate.isEmpty else { return .empty }
        if candidate.unicodeScalars.count > original.unicodeScalars.count * 3 / 2 + 16 { return .lengthRatio }
        if hasOuterQuotes(candidate), !hasOuterQuotes(original) { return .outerQuotes }
        if candidate.contains("```"), !original.contains("```") { return .codeFence }
        if digits(original) != digits(candidate) { return .newDigits }

        let originalIDs = identifiers(original)
        let candidateIDs = identifiers(candidate)
        if !candidateIDs.urls.isSubset(of: originalIDs.urls) { return .newURL }
        if !candidateIDs.emails.isSubset(of: originalIDs.emails) { return .newEmail }
        for entry in dictionary {
            let term = entry.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            if !term.isEmpty, original.contains(term), !candidate.contains(term) { return .dictionaryTermLost }
        }

        let originalHeard = words(original)
        let candidateHeard = words(candidate)
        guard !originalHeard.isEmpty, !candidateHeard.isEmpty else { return .empty }
        if negationCounts(originalHeard) != negationCounts(candidateHeard) { return .negationChanged }

        let originalWords = originalHeard.flatMap { pronounExpansions[$0] ?? [$0] }
        let candidateWords = candidateHeard.flatMap { pronounExpansions[$0] ?? [$0] }
        if candidateWords.count > originalWords.count * 2 + 4 { return .addedWords }
        let originalSet = Set(originalWords)
        let candidateSet = Set(candidateWords)
        let added = candidateWords.count(where: { !originalSet.contains($0) })
        let dropped = originalWords.count(where: { !candidateSet.contains($0) })
        if added > dropped || added > max(2, originalWords.count / 4) { return .addedWords }

        let originalPeople = counts(originalWords.filter { people.contains($0) })
        let candidatePeople = counts(candidateWords.filter { people.contains($0) })
        if candidatePeople.contains(where: { $0.value > originalPeople[$0.key, default: 0] }) {
            return .speakerChanged
        }
        let hearFix = originalWords.first == "hear" && originalWords.dropFirst() == candidateWords.dropFirst()
        if let newOpener = opener(candidateWords[...]),
           newOpener != opener(originalWords.drop(while: { fillers.contains($0) })),
           !(newOpener == "here" && hearFix) { return .preamble }

        if hasPreamble(original: original, candidate: candidate, hearFix: hearFix) { return .preamble }

        var remaining = counts(originalWords)
        var shared = 0
        for word in candidateWords where remaining[word, default: 0] > 0 {
            remaining[word, default: 0] -= 1
            shared += 1
        }
        if shared * 2 < candidateWords.count { return .contentOverlap }
        if !(originalWords.count <= 6 && candidateWords.count <= 3),
           shared * 2 < originalWords.count,
           !(added == 0 && keepsSelfCorrectionTail(originalWords, candidateWords)) { return .contentOverlap }
        return nil
    }

    private static func counts<S: Sequence>(_ words: S) -> [String: Int] where S.Element == String {
        var result: [String: Int] = [:]
        for word in words { result[word, default: 0] += 1 }
        return result
    }

    private static func negationCounts(_ words: [String]) -> [String: Int] {
        var result: [String: Int] = [:]
        var index = 0
        while index < words.count {
            let word = words[index]
            if word == "no", index + 1 < words.count, words[index + 1] == "wait" {
                index += 2
                continue
            }
            if negations.contains(word) { result[word, default: 0] += 1 }
            index += 1
        }
        return result
    }

    private static func digits(_ text: String) -> [Unicode.Scalar] {
        let cjk = "〇零一二两兩三四五六七八九十百千万萬亿億兆".unicodeScalars
        return text.unicodeScalars.filter { $0.properties.numericType != nil || cjk.contains($0) }
    }

    static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .filter { !$0.isEmpty }
    }

    private static func hasOuterQuotes(_ text: String) -> Bool {
        guard let first = text.first, let last = text.last else { return false }
        return (first == "\"" && last == "\"") || (first == "“" && last == "”") || (first == "‘" && last == "’")
    }

    private static func opener(_ words: ArraySlice<String>) -> String? {
        guard let first = words.first else { return nil }
        if first == "of", words.dropFirst().first == "course" { return "of course" }
        guard openers.contains(first) else { return nil }
        return first == "ok" ? "okay" : first
    }

    private static func hasPreamble(original: String, candidate: String, hearFix: Bool) -> Bool {
        let firstClause = candidate.prefix(while: { !".!?;\n。！？；".contains($0) })
        if !hasRealColon(original[...]), hasRealColon(firstClause) { return true }
        let original = original.lowercased().replacingOccurrences(of: "’", with: "'")
        let candidate = candidate.lowercased().replacingOccurrences(of: "’", with: "'")
        return preambles.contains { phrase in
            candidate.contains(phrase) && !original.contains(phrase) && !(hearFix && phrase == "here is the")
        }
    }

    private static func hasRealColon(_ text: Substring) -> Bool {
        text.indices.contains { index in
            guard ":：".contains(text[index]) else { return false }
            guard index > text.startIndex, text.index(after: index) < text.endIndex else { return true }
            return !text[text.index(before: index)].isNumber || !text[text.index(after: index)].isNumber
        }
    }

    private static func keepsSelfCorrectionTail(_ original: [String], _ cleaned: [String]) -> Bool {
        var last: (end: Int, start: Int)?
        for start in original.indices {
            for marker in selfCorrections where original[start...].starts(with: marker) {
                let end = start + marker.count
                if let previous = last, previous.end >= end {
                    if previous.end == end { last = (end, min(previous.start, start)) }
                } else {
                    last = (end, start)
                }
            }
        }
        guard let last, last.end < original.count else { return false }
        let tail = original[last.end...]
        let prefix = cleaned.count - tail.count
        return prefix >= 0 && prefix <= last.start && last.start - prefix <= tail.count + 2
            && cleaned.prefix(prefix).elementsEqual(original.prefix(prefix))
            && cleaned.suffix(tail.count).elementsEqual(tail)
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

import Foundation
import LVCore

/// Hex dictation/screen_vocabulary.rs. Terms are scoped to a single recording.
public enum ScreenVocabulary {
    static let maxTerms = 24
    private static let stopwords = ShortVocabularyTerms.words("""
    recent sidebar settings search home file edit view window help new open save close share more today
    info debug error warn todo fixme note trace
    """)
    private static let units = ShortVocabularyTerms.words("""
    fps khz mhz ghz px kb mb gb tb ms hz db kw cm mm km kg mg ml ns us ps s x p m g h w v k b
    """)

    public static func extract(documents: [String] = [], text: String, known: [DictionaryEntry] = []) -> [String] {
        var knownTerms = Set<String>()
        var shortSaved: [String: String] = [:]
        for entry in known {
            let term = entry.spellAs
            let letterCount = term.unicodeScalars.count(where: { $0.properties.isAlphabetic })
            let key = term.lowercased()
            if (3...4).contains(letterCount), entry.misheardAs.isEmpty {
                if !ShortVocabularyTerms.isStopword(term), shortSaved[key] == nil { shortSaved[key] = term }
            } else {
                knownTerms.insert(key)
            }
        }

        let textTokens = tokens(text)
        var output: [String] = []
        var seen = knownTerms
        for term in documents.flatMap(documentTerms) + ranked(textTokens, known: knownTerms) {
            if output.count == maxTerms { break }
            if seen.insert(term.lowercased()).inserted { output.append(term) }
        }
        if !shortSaved.isEmpty {
            for token in tokens(documents.joined(separator: " ")) + textTokens {
                let key = token.text.lowercased()
                guard let canonical = shortSaved.removeValue(forKey: key) else { continue }
                if let existing = output.firstIndex(where: { $0.lowercased() == key }) {
                    output[existing] = canonical
                } else if output.count < maxTerms {
                    output.append(canonical)
                } else {
                    output[maxTerms - 1] = canonical
                }
                if shortSaved.isEmpty { break }
            }
        }
        return output
    }

    public static func documentBasename(_ raw: String) -> String? {
        var path = String(raw.prefix(while: { $0 != "?" && $0 != "#" })).trimmingCharacters(in: .whitespacesAndNewlines)
        if path.prefix(7).lowercased() == "file://" {
            path = String(path.dropFirst(7))
            if let slash = path.firstIndex(of: "/") { path = String(path[slash...]) }
        }
        guard let last = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last else { return nil }
        let bytes = Array(last.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        var decoded: [UInt8] = []
        var index = 0
        while index < bytes.count {
            if bytes[index] == 37, index + 2 < bytes.count,
               let value = UInt8(String(decoding: bytes[(index + 1)...(index + 2)], as: UTF8.self), radix: 16) {
                decoded.append(value)
                index += 3
            } else {
                decoded.append(bytes[index])
                index += 1
            }
        }
        guard let decoded = String(bytes: decoded, encoding: .utf8) else { return nil }
        let clean = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.unicodeScalars.count <= 128, clean.unicodeScalars.contains(where: { $0.properties.isAlphabetic }) else { return nil }
        return clean
    }

    private struct Token {
        let text: String
        let sentenceStart: Bool
    }

    private struct Candidate {
        let term: String
        let first: Int
        var count: Int
        var tier: Int
    }

    private static func ranked(_ tokens: [Token], known: Set<String>) -> [String] {
        var found: [String: Candidate] = [:]
        for (index, token) in tokens.enumerated() {
            let count = token.text.unicodeScalars.count
            guard (acronym(token.text) ? 2...32 : 3...32).contains(count), !blocked(token.text) else { continue }
            let key = token.text.lowercased()
            guard !known.contains(key) else { continue }
            let tier: Int
            if looksLikeTerm(token) { tier = 0 }
            else if ShortVocabularyTerms.isTechnical(token.text) { tier = 1 }
            else { continue }
            if var candidate = found[key] {
                candidate.count += 1
                candidate.tier = min(candidate.tier, tier)
                found[key] = candidate
            } else {
                found[key] = Candidate(term: token.text, first: index, count: 1, tier: tier)
            }
        }
        return found.values.sorted { (-$0.count, $0.tier, $0.first) < (-$1.count, $1.tier, $1.first) }
            .prefix(maxTerms).map(\.term)
    }

    private static func documentTerms(_ basename: String) -> [String] {
        let parts = basename.split(separator: ".").map(String.init)
        guard let stem = parts.first else { return [] }
        var output: [String] = []
        if (3...32).contains(stem.unicodeScalars.count), !blocked(stem),
           !["untitled", "document", "index", "readme"].contains(stem.lowercased()),
           looksLikeTerm(Token(text: stem, sentenceStart: false)) || ShortVocabularyTerms.isTechnical(stem) {
            output.append(stem)
        }
        for part in parts.dropFirst() where ShortVocabularyTerms.isTechnical(part) {
            if !output.contains(where: { $0.lowercased() == part.lowercased() }) { output.append(part) }
        }
        return output
    }

    private static func tokens(_ text: String) -> [Token] {
        let scalars = Array(text.unicodeScalars)
        let separators: Set<Unicode.Scalar> = [".", "-", "_"]
        var output: [Token] = []
        var start: Int?
        var inCJK: Bool?
        func emit(_ end: Int) {
            guard var lower = start else { return }
            var upper = end
            while lower < upper && separators.contains(scalars[lower]) { lower += 1 }
            while lower < upper && separators.contains(scalars[upper - 1]) { upper -= 1 }
            guard lower < upper else { return }
            let previous = scalars[..<lower].reversed().first { $0 == "\n" || $0 == "\r" || !$0.properties.isWhitespace }
            let sentence = previous.map { "\n\r.!?。！？".unicodeScalars.contains($0) } ?? true
            output.append(Token(text: String(String.UnicodeScalarView(scalars[lower..<upper])), sentenceStart: sentence))
        }
        for (index, scalar) in scalars.enumerated() {
            if scalar.isVocabularyAlphanumeric {
                let cjk = isCJK(scalar)
                if let inCJK, inCJK != cjk {
                    emit(index)
                    start = index
                } else if start == nil {
                    start = index
                }
                inCJK = cjk
            } else if separators.contains(scalar), inCJK != true {
                if start == nil { start = index }
            } else {
                emit(index)
                start = nil
                inCJK = nil
            }
        }
        emit(scalars.count)
        return output
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x1100...0x11ff, 0x3040...0x30ff, 0x3130...0x318f, 0x31f0...0x31ff,
             0x3400...0x4dbf, 0x4e00...0x9fff, 0xac00...0xd7af,
             0xf900...0xfaff, 0x20000...0x2fa1f: true
        default: false
        }
    }

    private static func acronym(_ text: String) -> Bool {
        (2...6).contains(text.unicodeScalars.count)
            && text.unicodeScalars.allSatisfy { $0.properties.isAlphabetic && $0.properties.isUppercase }
    }

    private static func blocked(_ text: String) -> Bool {
        stopwords.contains(text.lowercased())
            || (text.unicodeScalars.count <= 4 && ShortVocabularyTerms.isStopword(text))
    }

    private static func looksLikeTerm(_ token: Token) -> Bool {
        let chars = token.text.unicodeScalars
        let letters = chars.count(where: { $0.properties.isAlphabetic })
        guard letters > 0 else { return false }
        if chars.contains(where: \.isASCIIDigit) { return plausibleDigits(token.text) }
        if acronym(token.text) { return true }
        guard chars.count(where: { $0.properties.isUppercase }) != letters else { return false }
        return chars.dropFirst().contains(where: { $0.properties.isUppercase }) || technicalKebab(token.text)
            || (!token.sentenceStart && chars.first?.properties.isUppercase == true)
    }

    private static func plausibleDigits(_ text: String) -> Bool {
        let scalars = text.unicodeScalars
        let digits = scalars.count(where: \.isASCIIDigit)
        let count = scalars.count
        let upper = scalars.contains(where: { $0.properties.isUppercase })
        let lower = text.lowercased()
        guard !scalars.allSatisfy({ "0123456789abcdefABCDEF".unicodeScalars.contains($0) }),
              digits * 3 <= count * 2, upper || digits * 2 < count,
              !(count > 12 && upper && scalars.contains(where: { $0.properties.isLowercase })) else { return false }
        func suffixed(_ suffixes: some Sequence<String>, extra: String) -> Bool {
            suffixes.contains { suffix in
                guard lower.hasSuffix(suffix) else { return false }
                let prefix = lower.dropLast(suffix.count).unicodeScalars
                return prefix.contains(where: \.isASCIIDigit)
                    && prefix.allSatisfy { $0.isASCIIDigit || extra.unicodeScalars.contains($0) }
            }
        }
        return !suffixed(["st", "nd", "rd", "th"], extra: "")
            && !suffixed(["am", "pm"], extra: ".:") && !suffixed(units, extra: ".-")
    }

    static func technicalKebab(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard (5...32).contains(text.utf8.count), (2...3).contains(parts.count),
              parts.allSatisfy({ $0.utf8.count >= 2 && $0.utf8.allSatisfy { (97...122).contains($0) } }),
              parts.contains(where: { $0.utf8.count >= 3 }), !parts.contains(where: kebabNumbers.contains),
              !kebabPrefixes.contains(parts[0]), !kebabSuffixes.contains(parts[parts.count - 1]) else { return false }
        return parts.count != 3 || !kebabConnectors.contains(parts[1])
    }

    private static let kebabConnectors = ShortVocabularyTerms.words("to by of in on or and for the a an as at")
    private static let kebabPrefixes = ShortVocabularyTerms.words("""
    re pre post non sub co de un anti auto bi inter intra macro micro mid mini multi over under out self
    cross semi super ultra hyper meta pseudo quasi vice ex pro all well ill high low long short full part
    real end one two three four five six seven eight nine ten twenty thirty forty fifty sixty seventy eighty
    ninety first second third next last old new good bad hard soft fast slow open closed free read write opt
    log sign check set follow stand start break roll drop pick pop pull push put cut run hand hands side
    step day year time user client server fine top bottom left right front back in on up off by to for of at
    no so as
    """)
    private static let kebabSuffixes = ShortVocabularyTerms.words("""
    in out up down on off by to for of at into onto over under away back through around along apart aside
    ahead only free safe wise like wide based driven oriented aware friendly ready specific related bound
    first last most less more known made built born grown held kept left sent seen done gone run set cut put
    led fed paid said read time term scale level grade style type kind side hand way day days week weeks
    month months year years hour hours minute minutes second seconds old new offs ups ins outs ons
    """)
    private static let kebabNumbers = ShortVocabularyTerms.words("""
    zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen
    seventeen eighteen nineteen twenty thirty forty fifty sixty seventy eighty ninety hundred thousand half
    quarter first second third fourth fifth
    """)
}

extension ScreenVocabulary {
    /// Saved entries occupy the first 128 slots. A short saved term can still
    /// be corroborated by an on-screen occurrence without using a second slot.
    public static func biasTerms(saved: [String], screen: [String]) -> [String] {
        let visible = Set(screen.map { $0.lowercased() })
        var seen = Set<String>()
        return (saved + screen).filter { seen.insert($0.lowercased()).inserted }
            .prefix(128).filter { visible.contains($0.lowercased()) }
    }

    /// Text-level fallback for the bundled greedy joint, which exports only
    /// the winning token and cannot score alternative acoustic hypotheses.
    public struct Bias: Sendable {
        private struct Term: Sendable {
            let surface: String
            let letters: String
            let skeleton: String
        }

        private let terms: [Term]

        public init(terms: [String]) {
            self.terms = terms.compactMap { term in
                let letters = ShortVocabularyTerms.normalized(term)
                guard !letters.isEmpty else { return nil }
                return Term(surface: term, letters: letters, skeleton: ShortVocabularyTerms.skeleton(letters))
            }
        }

        public func spelling(for words: ArraySlice<String>) -> String? {
            let phrase = words.joined(separator: " ")
            let heard = phrase.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            guard !heard.isEmpty else { return nil }
            if words.count > 1, heard.contains(where: { ".!?,;:。！？".contains($0) }) { return nil }
            let letters = ShortVocabularyTerms.normalized(heard)
            let skeleton = ShortVocabularyTerms.skeleton(letters)
            guard let surface = phrase.range(of: heard, options: .literal) else { return nil }
            if let exact = terms.first(where: { $0.letters == letters }) {
                return phrase.replacingCharacters(in: surface, with: exact.surface)
            }
            guard !ShortVocabularyTerms.isStopword(heard), skeleton.unicodeScalars.count >= 2 else { return nil }
            var best: Term?
            var bestDistance = Int.max
            for term in terms where term.skeleton == skeleton {
                let length = term.letters.unicodeScalars.count
                let heardLength = letters.unicodeScalars.count
                let limit = length >= 6 ? 2 : 1
                guard length >= 3, heardLength >= 3, abs(length - heardLength) <= limit else { continue }
                let distance = ShortVocabularyTerms.distance(term.letters, letters)
                if distance <= limit, distance < bestDistance {
                    best = term
                    bestDistance = distance
                }
            }
            guard let best else { return nil }
            return phrase.replacingCharacters(in: surface, with: best.surface)
        }
    }
}

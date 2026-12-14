import Foundation
import LVCore

/// The name-only learning rules in Hex's dictation/correction_terms.rs and vocabulary.rs.
public enum LearnedVocabulary {
    private static let maxTerms = 5
    private static let maxWords = 400
    private static let maxTermLength = 64
    private static let maxEntries = 500

    /// Session-local evidence from independent paste watches. The first observation
    /// retains only a process-randomized fingerprint of the two short words.
    public struct Evidence {
        private static let capacity = 512
        private var pending: [Int] = []
        private var confirmed: [String] = []

        public init() {}

        public var suggestions: [String] { confirmed }

        public mutating func dismiss(_ spelling: String) {
            confirmed.removeAll { $0 == spelling }
        }

        public mutating func observe(baseline: String, inserted: String, edited: String, known: [DictionaryEntry]) {
            guard let pair = LearnedVocabulary.correction(baseline: baseline, inserted: inserted, edited: edited),
                  !LearnedVocabulary.knownNames(known).contains(pair.spelling.lowercased()),
                  !confirmed.contains(where: { $0.lowercased() == pair.spelling.lowercased() })
            else { return }
            var hasher = Hasher()
            hasher.combine(pair.heard.lowercased())
            hasher.combine(pair.spelling)
            let key = hasher.finalize()
            if let index = pending.firstIndex(of: key) {
                pending.remove(at: index)
                if confirmed.count >= Self.capacity { confirmed.removeFirst() }
                confirmed.append(pair.spelling)
            } else {
                if pending.count >= Self.capacity { pending.removeFirst() }
                pending.append(key)
            }
        }
    }

    private static func correction(baseline: String, inserted: String, edited: String) -> (heard: String, spelling: String)? {
        let inserted = inserted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inserted.isEmpty, baseline.utf8.count <= 8_192, edited.utf8.count <= 8_192,
              let paste = lastWholeWord(in: baseline, matching: inserted),
              baseline.range(of: inserted, options: .literal, range: baseline.startIndex..<paste.lowerBound) == nil,
              baseline.range(of: inserted, options: .literal, range: paste.upperBound..<baseline.endIndex) == nil
        else { return nil }
        let prefix = baseline[..<paste.lowerBound]
        let suffix = baseline[paste.upperBound...]
        guard edited.hasPrefix(prefix), edited.hasSuffix(suffix),
              edited.count >= prefix.count + suffix.count else { return nil }
        let revision = String(edited.dropFirst(prefix.count).dropLast(suffix.count))
        let old = tokenize(inserted)
        let new = tokenize(revision)
        guard old.count <= maxWords, new.count <= maxWords else { return nil }
        let hunks = differences(old, new)
        guard hunks.count == 1, let hunk = hunks.first,
              hunk.removed.count == 1, hunk.added.count == 1 else { return nil }
        let before = old[hunk.removed.lowerBound]
        let after = new[hunk.added.lowerBound]
        let heard = before.word.lowercased()
        let spelling = after.word.lowercased()
        guard nameLike(after), plainName(before), plainName(after), heard != spelling,
              heard.first == spelling.first, spelling.difference(from: heard).count <= 2,
              String(inserted[..<before.start]) == String(revision[..<after.start]),
              String(inserted[before.end...]) == String(revision[after.end...]),
              let punctuation = safeSuffix(inserted[before.start..<before.end], word: before.word),
              punctuation == safeSuffix(revision[after.start..<after.end], word: after.word)
        else { return nil }
        return (before.word, after.word)
    }

    private static func plainName(_ token: Token) -> Bool {
        (3...maxTermLength).contains(token.word.count) && token.word.allSatisfy(\.isLetter)
    }

    private static func safeSuffix(_ token: Substring, word: String) -> Substring? {
        guard token.hasPrefix(word) else { return nil }
        let suffix = token.dropFirst(word.count)
        return suffix.count <= 1 && suffix.allSatisfy { ",.!?".contains($0) } ? suffix : nil
    }

    public static func terms(baseline: String, inserted: String, edited: String, known: [DictionaryEntry] = []) -> [String] {
        let inserted = inserted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inserted.isEmpty, edited != baseline,
              let paste = lastWholeWord(in: baseline, matching: inserted) else { return [] }
        let old = tokenize(baseline)
        let new = tokenize(edited)
        guard old.count <= maxWords, new.count <= maxWords,
              let first = old.firstIndex(where: { paste.contains($0.start) }),
              let last = old.lastIndex(where: { paste.contains($0.start) }) else { return [] }
        let span = first..<(last + 1)
        let contained = differences(old, new).filter {
            $0.removed.lowerBound >= span.lowerBound && $0.removed.upperBound <= span.upperBound
        }
        let changed = contained.reduce(0) { $0 + $1.removed.count }
        guard changed <= max(3, span.count * 60 / 100) else { return [] }
        var names = knownNames(known)
        var output: [String] = []
        for edit in contained where !edit.removed.isEmpty && !edit.added.isEmpty {
            for phrase in phrases(new[edit.added]) {
                if phrase.unicodeScalars.count <= maxTermLength, names.insert(phrase.lowercased()).inserted {
                    output.append(phrase)
                    if output.count == maxTerms { return output }
                }
            }
        }
        return output
    }

    /// Append new spellings, preserving existing spellings, aliases and row identity.
    @discardableResult
    public static func insert(_ terms: [String], into entries: inout [DictionaryEntry]) -> Int {
        var names = knownNames(entries)
        var changes = 0
        for raw in terms {
            if entries.count >= maxEntries { break }
            let term = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !term.isEmpty, term.unicodeScalars.count <= maxTermLength,
                  names.insert(term.lowercased()).inserted else { continue }
            entries.append(DictionaryEntry(spellAs: term))
            changes += 1
        }
        return changes
    }

    private static func knownNames(_ entries: [DictionaryEntry]) -> Set<String> {
        Set(entries.flatMap { [$0.spellAs] + $0.misheardAs }.map { $0.lowercased() })
    }

    private struct Token {
        let word: String
        let start: String.Index
        let end: String.Index
        let sentenceStart: Bool
    }

    private struct Hunk {
        let removed: Range<Int>
        let added: Range<Int>
    }

    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        let scalars = text.unicodeScalars
        var start: String.Index?
        let lineBreaks: Set<Unicode.Scalar> = ["\n", "\r", "\u{2028}", "\u{2029}"]
        let closers = CharacterSet(charactersIn: "\"'”’)]")
        let closingCJK = ["」", "』", "）", "】", "》", "〉"]
        func push(_ start: String.Index, _ end: String.Index) {
            let sentenceStart = if let previous = tokens.last {
                scalars[previous.end..<start].contains(where: lineBreaks.contains)
                    || String(scalars[previous.start..<previous.end]).trimmingCharacters(in: closers)
                        .unicodeScalars.last.map { ":.!?：。！？．".unicodeScalars.contains($0) } == true
                    || (previous.sentenceStart && closingCJK.contains(String(scalars[previous.start..<previous.end])))
            } else {
                true
            }
            let token = scalars[start..<end]
            let word: String
            if let first = token.firstIndex(where: \.isVocabularyAlphanumeric),
               let last = token.lastIndex(where: \.isVocabularyAlphanumeric) {
                word = String(token[first...last])
            } else {
                word = ""
            }
            tokens.append(Token(word: word, start: start, end: end, sentenceStart: sentenceStart))
        }
        for index in scalars.indices {
            let char = scalars[index]
            if char.properties.isWhitespace || standsAlone(char) {
                if let begin = start { push(begin, index) }
                start = nil
                if !char.properties.isWhitespace { push(index, scalars.index(after: index)) }
            } else if start == nil {
                start = index
            }
            if tokens.count > maxWords { return tokens }
        }
        if let start { push(start, scalars.endIndex) }
        return tokens
    }

    private static func standsAlone(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3000...0x30ff, 0x3400...0x4dbf, 0x4e00...0x9fff, 0xf900...0xfaff, 0x20000...0x3ffff: true
        case 0xfe30...0xfe4f, 0xff00...0xff65: !scalar.isVocabularyAlphanumeric
        default: false
        }
    }

    private static func lastWholeWord(in text: String, matching word: String) -> Range<String.Index>? {
        func boundary(_ scalar: Unicode.Scalar) -> Bool { !scalar.isVocabularyAlphanumeric || standsAlone(scalar) }
        let scalars = text.unicodeScalars
        let leftFree = word.unicodeScalars.first.map(boundary) ?? false
        let rightFree = word.unicodeScalars.last.map(boundary) ?? false
        var end = text.endIndex
        while let match = text.range(of: word, options: [.backwards, .literal], range: text.startIndex..<end) {
            let left = leftFree || match.lowerBound == scalars.startIndex
                || boundary(scalars[scalars.index(before: match.lowerBound)])
            let right = rightFree || match.upperBound == scalars.endIndex || boundary(scalars[match.upperBound])
            if left && right { return match }
            end = match.lowerBound
        }
        return nil
    }

    /// Gaps between matched words in the longest common subsequence.
    private static func differences(_ previous: [Token], _ edited: [Token]) -> [Hunk] {
        let rows = previous.count
        let columns = edited.count
        let width = columns + 1
        var lengths = Array(repeating: UInt16(0), count: (rows + 1) * width)
        for row in previous.indices.reversed() {
            for column in edited.indices.reversed() {
                let index = row * width + column
                lengths[index] = if previous[row].word == edited[column].word {
                    lengths[index + width + 1] + 1
                } else {
                    max(lengths[index + width], lengths[index + 1])
                }
            }
        }
        var hunks: [Hunk] = []
        var row = 0
        var column = 0
        var removed = 0
        var added = 0
        while row < rows && column < columns {
            if previous[row].word == edited[column].word {
                if removed < row || added < column { hunks.append(Hunk(removed: removed..<row, added: added..<column)) }
                row += 1
                column += 1
                removed = row
                added = column
            } else if lengths[(row + 1) * width + column] >= lengths[row * width + column + 1] {
                row += 1
            } else {
                column += 1
            }
        }
        if removed < rows || added < columns { hunks.append(Hunk(removed: removed..<rows, added: added..<columns)) }
        return hunks
    }

    private static func phrases(_ tokens: ArraySlice<Token>) -> [String] {
        var output: [String] = []
        var run: [String] = []
        for token in tokens {
            if nameLike(token) {
                if run.count < 3 { run.append(token.word) }
            } else if !run.isEmpty {
                output.append(run.joined(separator: " "))
                run.removeAll(keepingCapacity: true)
            }
        }
        if !run.isEmpty { output.append(run.joined(separator: " ")) }
        return output
    }

    private static func nameLike(_ token: Token) -> Bool {
        let chars = token.word.unicodeScalars
        let letters = chars.filter { $0.properties.isAlphabetic }
        guard letters.count >= 2,
              token.word.split(whereSeparator: { $0 == "'" || $0 == "’" }).first?.lowercased() != "i" else { return false }
        let upper = letters.contains(where: { $0.properties.isUppercase })
        let lower = letters.contains(where: { $0.properties.isLowercase })
        return (upper && (!lower || chars.dropFirst().contains(where: { $0.properties.isUppercase })))
            || chars.contains(where: \.isASCIIDigit)
            || (!token.sentenceStart && chars.first?.properties.isUppercase == true)
    }
}

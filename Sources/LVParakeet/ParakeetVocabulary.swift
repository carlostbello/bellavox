import Foundation
import LVCore

/// A word assembled from consecutive SentencePiece tokens. Times are seconds relative to the
/// transcribed span; `tokenRange` indexes the token array the word was built from, so later text
/// rewrites never destroy the alignment evidence.
public struct DecodedWord: Sendable, Equatable {
    public var text: String
    public var start: Double
    public var end: Double
    public var confidence: Float
    public var tokenRange: Range<Int>

    public init(text: String, start: Double, end: Double, confidence: Float, tokenRange: Range<Int>) {
        self.text = text
        self.start = start
        self.end = end
        self.confidence = confidence
        self.tokenRange = tokenRange
    }

    public var midpoint: Double { (start + end) / 2 }

    public var timedWord: TimedWord {
        TimedWord(text: text, start: start, end: end, confidence: confidence)
    }
}

/// ID → piece table for Parakeet TDT v2 (`parakeet_vocab.json`, a JSON object of id-string →
/// piece). Only ids `0..<textTokenCount` are text; `blankId` is handled before lookup and the
/// surplus JSON keys (1024...1030 in the pinned file) are ignored by rule.
public struct ParakeetVocabulary: Sendable, Equatable {
    /// SentencePiece word-boundary marker U+2581.
    public static let boundary: Character = "\u{2581}"
    public static let unknownPiece = "<unk>"

    public let pieces: [String]
    public let blankId: Int

    public var textTokenCount: Int { pieces.count }

    public init(pieces: [String], blankId: Int) {
        self.pieces = pieces
        self.blankId = blankId
    }

    /// Parses the JSON object. Every id in `0..<textTokenCount` must be present.
    public init(jsonData: Data, textTokenCount: Int = 1024, blankId: Int = 1024, componentId: String = "asr") throws {
        let table: [String: String]
        do {
            table = try JSONDecoder().decode([String: String].self, from: jsonData)
        } catch {
            throw ModelError.contractViolation(component: componentId, reason: "parakeet_vocab.json is not an object of id to piece strings")
        }
        guard textTokenCount > 0, blankId >= textTokenCount else {
            throw ModelError.contractViolation(component: componentId, reason: "invalid vocabulary contract (textTokenCount \(textTokenCount), blankId \(blankId))")
        }
        var pieces = [String?](repeating: nil, count: textTokenCount)
        for (key, piece) in table {
            guard let id = Int(key), id >= 0, id < textTokenCount else { continue }
            pieces[id] = piece
        }
        var resolved: [String] = []
        resolved.reserveCapacity(textTokenCount)
        for (id, piece) in pieces.enumerated() {
            guard let piece else {
                throw ModelError.contractViolation(component: componentId, reason: "parakeet_vocab.json missing id \(id)")
            }
            resolved.append(piece)
        }
        self.init(pieces: resolved, blankId: blankId)
    }

    public init(contentsOf url: URL, textTokenCount: Int = 1024, blankId: Int = 1024, componentId: String = "asr") throws {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ModelError.missingFile(component: componentId, path: url.lastPathComponent)
        }
        try self.init(jsonData: data, textTokenCount: textTokenCount, blankId: blankId, componentId: componentId)
    }

    /// Piece for a text token id, or nil for blank / out of range.
    public func piece(_ id: Int) -> String? {
        guard id >= 0, id < pieces.count else { return nil }
        return pieces[id]
    }

    /// Concatenates pieces in order, turning `▁` into word boundaries. Blank, out-of-range and
    /// `<unk>` tokens contribute no text. Leading/trailing boundaries are trimmed.
    public func detokenize(_ ids: [Int]) -> String {
        var text = ""
        for id in ids {
            guard let piece = piece(id), piece != Self.unknownPiece else { continue }
            for character in piece {
                text.append(character == Self.boundary ? " " : character)
            }
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// Groups timed tokens into words: a piece starting with `▁` opens a new word, other pieces
    /// continue the current one. Pure closing punctuation that arrives as its own word is attached
    /// to the previous word instead of inventing an acoustic word. `<unk>` contributes no text and
    /// zeroes the word's confidence. Word time spans its tokens; adjacent estimated ends are
    /// clipped so a word never ends after the next one starts (starts are never reordered).
    public static func words(from tokens: [TimedToken]) -> [DecodedWord] {
        var words: [DecodedWord] = []
        var probabilitySums: [Float] = []
        var hasUnknown: [Bool] = []

        for (index, token) in tokens.enumerated() {
            let piece = token.piece
            let isUnknown = piece == unknownPiece
            let startsWord = piece.first == boundary
            let body = isUnknown ? "" : String(piece.drop { $0 == boundary }).replacingOccurrences(of: String(boundary), with: " ")

            if startsWord || words.isEmpty {
                if startsWord, !body.isEmpty, !words.isEmpty, isClosingPunctuation(body) {
                    let last = words.count - 1
                    words[last].text += body
                    words[last].end = max(words[last].end, token.end)
                    words[last].tokenRange = words[last].tokenRange.lowerBound..<(index + 1)
                    probabilitySums[last] += token.probability
                    hasUnknown[last] = hasUnknown[last] || isUnknown
                    continue
                }
                words.append(DecodedWord(text: body, start: token.start, end: token.end, confidence: 0, tokenRange: index..<(index + 1)))
                probabilitySums.append(token.probability)
                hasUnknown.append(isUnknown)
            } else {
                let last = words.count - 1
                words[last].text += body
                words[last].end = max(words[last].end, token.end)
                words[last].tokenRange = words[last].tokenRange.lowerBound..<(index + 1)
                probabilitySums[last] += token.probability
                hasUnknown[last] = hasUnknown[last] || isUnknown
            }
        }

        var result: [DecodedWord] = []
        result.reserveCapacity(words.count)
        for i in words.indices {
            var word = words[i]
            word.text = word.text.trimmingCharacters(in: .whitespaces)
            guard !word.text.isEmpty else { continue }
            let count = Float(word.tokenRange.count)
            word.confidence = hasUnknown[i] ? 0 : min(1, max(0, probabilitySums[i] / max(1, count)))
            result.append(word)
        }
        normalizeEnds(&result)
        return result
    }

    /// Clips each word's end to the next word's start (never below its own start).
    public static func normalizeEnds(_ words: inout [DecodedWord]) {
        guard words.count > 1 else { return }
        for i in 0..<(words.count - 1) where words[i].end > words[i + 1].start {
            words[i].end = max(words[i].start, words[i + 1].start)
        }
    }

    private static let closingPunctuation: Set<Character> = [".", ",", "!", "?", ";", ":", "…", ")", "]", "}", "%"]

    static func isClosingPunctuation(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { closingPunctuation.contains($0) }
    }
}

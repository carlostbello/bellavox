import Foundation

/// Hex cleanup/v2/safety.rs (#3564), adapted to the cleanup model's plain
/// text output. Restore just the two omitted clause words.
public enum CleanupClauseSafety {
    private static let subordinators: Set<String> = ["when", "whenever", "what", "whatever", "if"]

    public static func preserveIMean(original: String, candidate: String) -> String {
        let source = original.split(whereSeparator: \.isWhitespace)
        guard source.count >= 3 else { return candidate }
        let normalized = source.map(normalize)
        let clausePairs = source.indices.dropFirst().dropLast().filter { index in
            normalized[index] == "i" && normalized[index + 1] == "mean"
                && subordinators.contains(normalized[index - 1])
                && source[index - 1].unicodeScalars.last?.isVocabularyAlphanumeric == true
        }
        guard !clausePairs.isEmpty else { return candidate }
        let output = candidate.split(whereSeparator: \.isWhitespace)
        let changes = output.map(normalize).difference(from: normalized)
        var removed = Set<Int>()
        var inserted = Set<Int>()
        for change in changes {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var kept: [Int: Int] = [:]
        var index = 0
        for sourceIndex in source.indices where !removed.contains(sourceIndex) {
            while inserted.contains(index) { index += 1 }
            kept[sourceIndex] = index
            index += 1
        }
        var repaired = candidate
        for pair in clausePairs.reversed() where removed.contains(pair) && removed.contains(pair + 1) {
            guard let anchor = kept[pair - 1] else { continue }
            // Insert before a comma or terminal mark supplied by cleanup so
            // the recovered subject and verb stay inside their clause.
            let word = output[anchor]
            let suffixStart = normalizeEnd(word)
            repaired.insert(contentsOf: " " + String(source[pair]) + " " + String(source[pair + 1]), at: suffixStart)
        }
        return repaired
    }

    private static func normalize(_ word: Substring) -> String {
        word.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).lowercased()
    }

    private static func normalizeEnd(_ word: Substring) -> String.Index {
        guard let last = word.lastIndex(where: { $0.isLetter || $0.isNumber }) else { return word.endIndex }
        return word.index(after: last)
    }
}

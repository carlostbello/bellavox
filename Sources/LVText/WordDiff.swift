import Foundation

/// Word-level diff between the raw transcript and the final (cleaned) text, for the history and
/// Paste Last inspectors. Pure and total; whitespace is normalized to single spaces.
public enum WordDiff {
    public enum Kind: Sendable, Equatable {
        case same, removed, added
    }

    public struct Run: Sendable, Equatable {
        public let kind: Kind
        public let text: String
        public init(kind: Kind, text: String) {
            self.kind = kind
            self.text = text
        }
    }

    /// Inputs longer than this many words fall back to "all removed, all added" so the
    /// quadratic LCS stays cheap on the main thread.
    public static let maximumWords = 1_500

    public static func diff(_ old: String, _ new: String) -> [Run] {
        let a = old.split(whereSeparator: \.isWhitespace).map(String.init)
        let b = new.split(whereSeparator: \.isWhitespace).map(String.init)
        if a == b { return a.isEmpty ? [] : [Run(kind: .same, text: a.joined(separator: " "))] }
        guard a.count <= maximumWords, b.count <= maximumWords else {
            return coalesce(a.map { (Kind.removed, $0) } + b.map { (Kind.added, $0) })
        }
        // LCS table over words.
        let n = a.count, m = b.count
        var table = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        if n > 0 && m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    table[i][j] = a[i] == b[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
                }
            }
        }
        var words: [(Kind, String)] = []
        var i = 0, j = 0
        while i < n && j < m {
            if a[i] == b[j] {
                words.append((.same, a[i])); i += 1; j += 1
            } else if table[i + 1][j] >= table[i][j + 1] {
                words.append((.removed, a[i])); i += 1
            } else {
                words.append((.added, b[j])); j += 1
            }
        }
        while i < n { words.append((.removed, a[i])); i += 1 }
        while j < m { words.append((.added, b[j])); j += 1 }
        return coalesce(words)
    }

    static func coalesce(_ words: [(Kind, String)]) -> [Run] {
        var runs: [Run] = []
        for (kind, word) in words {
            if let last = runs.last, last.kind == kind {
                runs[runs.count - 1] = Run(kind: kind, text: last.text + " " + word)
            } else {
                runs.append(Run(kind: kind, text: word))
            }
        }
        return runs
    }

    /// Word count used by history statistics (whitespace-separated tokens).
    public static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }
}

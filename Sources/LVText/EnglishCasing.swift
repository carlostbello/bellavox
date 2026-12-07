import Foundation

/// Deterministic English casing ported from Hex’s src/dictation/english_casing.rs.
enum EnglishCasing {
    static let abbreviations: Set<String> = [
        "al", "am", "approx", "apr", "apt", "assn", "aug", "ave", "bldg", "blvd", "bros", "ca", "capt", "cf",
        "ch", "cm", "co", "col", "corp", "ct", "dec", "dept", "dr", "ed", "eds", "eg", "est", "et", "etc",
        "ext", "feb", "fig", "figs", "fl", "fri", "ft", "gen", "gov", "hon", "hr", "hrs", "ibid", "ie", "inc",
        "jan", "jr", "jul", "jun", "kg", "km", "lb", "lbs", "llc", "ln", "lt", "ltd", "mar", "max", "mg", "mi",
        "min", "mm", "mon", "mr", "mrs", "ms", "mt", "mx", "no", "nos", "nov", "oct", "oz", "plc", "pm", "pp",
        "prof", "pt", "rd", "rep", "rev", "sat", "sc", "sec", "sen", "sep", "sept", "seq", "sgt", "sq", "sr",
        "st", "ste", "sun", "thu", "thur", "thurs", "tue", "tues", "v", "viz", "vol", "vols", "vs", "wed",
    ]

    private static let cliCommands: Set<String> = [
        "bunx", "chmod", "chown", "journalctl", "kubectl", "mkdir", "npm", "npx", "pnpm", "podman", "pytest",
        "rustc", "rustup", "sudo", "systemctl",
    ]

    private static let cliSubcommands: Set<String> = [
        "branch", "build", "check", "checkout", "clippy", "clone", "commit", "diff", "fetch", "fmt", "install",
        "log", "merge", "nextest", "pull", "push", "rebase", "run", "stash", "status", "test",
    ]

    private static let nonPronounPredecessors: Set<String> = [
        "appendix", "chapter", "char", "const", "f32", "f64", "flag", "for", "i16", "i32", "i64", "i8", "idx",
        "index", "int", "isize", "item", "let", "letter", "mut", "option", "param", "parameter", "part",
        "section", "size_t", "u16", "u32", "u64", "u8", "uint", "usize", "var", "variable", "vol.", "volume",
    ]

    private static let continuations: Set<String> = [
        "about", "above", "across", "against", "along", "although", "among", "and", "around", "at", "because",
        "before", "behind", "below", "beneath", "beside", "besides", "between", "beyond", "but", "by",
        "despite", "during", "except", "for", "from", "in", "inside", "into", "just", "near", "nor", "of",
        "off", "on", "onto", "or", "outside", "over", "per", "since", "though", "through", "throughout", "to",
        "toward", "towards", "under", "underneath", "unless", "unlike", "until", "unto", "upon", "via",
        "whereas", "whether", "while", "with", "within", "without", "yet",
    ]

    private static let danglingAdverbs: Set<String> = [
        "actually", "basically", "certainly", "definitely", "literally", "maybe", "perhaps", "probably",
        "really", "simply",
    ]

    private static let clauseDanglers: Set<String> = [
        "a", "am", "an", "and", "are", "at", "be", "been", "but", "by", "can", "could", "did", "do", "does",
        "for", "from", "had", "has", "have", "he", "i", "if", "in", "into", "is", "it", "it's", "may", "might",
        "must", "my", "of", "on", "or", "our", "she", "should", "that", "the", "their", "they", "this", "to",
        "was", "we", "were", "when", "whether", "which", "while", "who", "will", "with", "without", "would",
        "you", "your",
    ]

    private static let initialFunctionWords: Set<String> = [
        "and", "but", "for", "he", "here", "i", "it", "nor", "or", "she", "so", "that", "there", "these",
        "they", "this", "those", "we", "yet", "you",
    ]

    private static let contractions: Set<String> = ["i", "i'm", "i'll", "i've", "i'd", "i’m", "i’ll", "i’ve", "i’d"]
    private static let initialOpeners = "(\"“"
    private static let proseClosers = ",?!;:\"”)]"

    private struct Token {
        let range: Range<String.Index>
        let lineStart: Bool
        let inCode: Bool
    }

    static func apply(_ text: String, protectedTerms: [String] = []) -> String {
        let spans = tokenize(text)
        guard !spans.isEmpty else { return text }
        var words = spans.map { String(text[$0.range]) }
        let original = words

        for index in words.indices where !spans[index].inCode {
            if let recased = recasePronoun(spans, words, at: index) { words[index] = recased }
        }

        let protected = Set(protectedTerms.compactMap { term -> String? in
            guard let first = term.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).first,
                  first.first?.isUppercase == true else { return nil }
            return first.lowercased()
        })
        for index in words.indices.dropFirst() where !spans[index].inCode && !spans[index].lineStart {
            if let lower = lowercaseContinuation(spans, words, at: index, protected: protected) {
                words[index] = lower
            }
        }

        for index in words.indices.dropFirst() where !spans[index].inCode && !spans[index - 1].inCode {
            if endsSentence(words[index - 1], atLineStart: spans[index - 1].lineStart),
               let capitalized = capitalizeFollower(words, at: index) {
                words[index] = capitalized
            }
        }
        guard words != original else { return text }
        var out = ""
        var cursor = text.startIndex
        for (span, word) in zip(spans, words) {
            out += text[cursor..<span.range.lowerBound]
            out += word
            cursor = span.range.upperBound
        }
        out += text[cursor...]
        return out
    }

    private static func tokenize(_ text: String) -> [Token] {
        var spans: [Token] = []
        var index = text.startIndex
        var lineStart = true
        var fenced = false
        var inline = false
        while index < text.endIndex {
            let char = text[index]
            if char.isWhitespace {
                if char.isNewline {
                    lineStart = true
                    inline = false
                }
                text.formIndex(after: &index)
                continue
            }
            let start = index
            var inCode = fenced || inline
            while index < text.endIndex, !text[index].isWhitespace {
                if text[index] == "`" {
                    if text[index...].hasPrefix("```") {
                        inCode = true
                        fenced.toggle()
                        inline = false
                        text.formIndex(&index, offsetBy: 3)
                        continue
                    }
                    if !fenced {
                        if inline {
                            inCode = true
                            inline = false
                        } else if text[text.index(after: index)...].prefix(while: { !$0.isNewline }).contains("`") {
                            inCode = true
                            inline = true
                        }
                    }
                }
                text.formIndex(after: &index)
            }
            spans.append(Token(range: start..<index, lineStart: lineStart, inCode: inCode))
            lineStart = false
        }
        return spans
    }

    private static func recasePronoun(_ spans: [Token], _ words: [String], at index: Int) -> String? {
        let token = words[index]
        let rest = token.drop(while: { initialOpeners.contains($0) })
        let lead = token[..<rest.startIndex]
        let core = trimEnd(rest, ",.?!;:\"”)")
        let trail = rest[core.endIndex...]
        guard contractions.contains(String(core)) else { return nil }
        if core == "i" {
            if (lead.contains("(") && trail.contains(")")) || trail.hasPrefix(":")
                || (spans[index].lineStart && trail == "." && index + 1 < words.count) { return nil }
            if index > 0 {
                let prev = words[index - 1]
                if prev.last.map({ "=+-*/%<>&|^[{".contains($0) }) == true || prev == "!"
                    || ["!=", "::", "->", "=>"].contains(where: prev.hasSuffix) { return nil }
                let prevClean = prev.drop(while: { "([{\"'“‘".contains($0) }).lowercased()
                if nonPronounPredecessors.contains(prevClean) { return nil }
            }
            if index + 1 < words.count {
                let next = words[index + 1]
                if next.first.map({ "=<>+-*/%[]{}&|^".contains($0) }) == true
                    || ["!=", "::", ".."].contains(where: next.hasPrefix) { return nil }
            }
        }
        return lead + "I" + core.dropFirst() + trail
    }

    private static func asciiLower(_ byte: UInt8) -> Bool { (97...122).contains(byte) }
    private static func asciiUpper(_ byte: UInt8) -> Bool { (65...90).contains(byte) }
    private static func asciiDigit(_ byte: UInt8) -> Bool { (48...57).contains(byte) }
    private static func asciiLetter(_ byte: UInt8) -> Bool { asciiLower(byte) || asciiUpper(byte) }

    private static func singleTitleWord(_ word: Substring) -> Bool {
        word.utf8.count >= 2 && word.utf8.first.map(asciiUpper) == true && word.utf8.dropFirst().allSatisfy(asciiLower)
    }

    private static func lowercaseProse(_ word: Substring) -> Bool {
        guard word.utf8.first.map(asciiLower) == true, word.utf8.last.map(asciiLower) == true else { return false }
        var apostrophes = 0
        for char in word {
            if char.asciiValue.map(asciiLower) == true { continue }
            guard char == "'" || char == "’", apostrophes == 0 else { return false }
            apostrophes += 1
        }
        return true
    }

    private static func pronoun(_ word: Substring) -> Bool {
        word.hasPrefix("I") && contractions.contains(word.lowercased())
    }

    private static func lowercaseContinuation(
        _ spans: [Token], _ words: [String], at index: Int, protected: Set<String>
    ) -> String? {
        guard !spans[index - 1].inCode, index + 1 < words.count, !spans[index + 1].lineStart else { return nil }
        let token = words[index]
        let trail = token.hasSuffix(",") ? "," : ""
        let core = token.dropLast(trail.count)
        guard singleTitleWord(core) else { return nil }
        let lower = core.lowercased()
        let adverb = danglingAdverbs.contains(lower)
        guard continuations.contains(lower) || adverb else { return nil }

        let previous = words[index - 1]
        let comma = previous.hasSuffix(",")
        let prevCore = previous.dropLast(comma ? 1 : 0).drop(while: { initialOpeners.contains($0) })
        let prevLower = prevCore.replacingOccurrences(of: "’", with: "'").lowercased()
        let atStart = index == 1 || spans[index - 1].lineStart
            || endsSentence(words[index - 2], atLineStart: spans[index - 2].lineStart)
        let multiUpper = prevCore.filter(\.isUppercase).count >= 2
            && prevCore.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || "'’".contains($0) }
        guard lowercaseProse(prevCore) || pronoun(prevCore) || multiUpper
            || (atStart && singleTitleWord(prevCore) && initialFunctionWords.contains(prevLower)) else { return nil }
        if adverb, comma || !clauseDanglers.contains(prevLower) { return nil }

        let next = words[index + 1].drop(while: { initialOpeners.contains($0) })
        let nextCore = trimEnd(trimEnd(next, proseClosers), ".")
        guard nextCore.utf8.first.map(asciiLower) == true || pronoun(nextCore)
            || nextCore.filter(\.isUppercase).count >= 2 else { return nil }
        if ["the", "a", "an"].contains(nextCore), index + 2 < words.count, !spans[index + 2].lineStart,
           singleTitleWord(trimEnd(trimEnd(words[index + 2][...], proseClosers), ".")) {
            return nil
        }
        guard !protected.contains(lower) else { return nil }
        return lower + trail
    }

    static func endsSentence(_ token: String, atLineStart: Bool) -> Bool {
        let stem = trimEnd(token[...], "\"')]}”’»")
        if stem.hasSuffix("?") || stem.hasSuffix("!") { return !stem.contains("://") }
        guard stem.hasSuffix("."), !stem.hasSuffix(".."), !stem.contains("…") else { return false }
        let clean = stem.dropLast().drop(while: { "([{\"'“‘«".contains($0) })
        guard !clean.isEmpty, !clean.hasPrefix("-") else { return false }
        if clean.utf8.count == 1, clean.utf8.allSatisfy(asciiLetter) { return false }
        if atLineStart, clean.utf8.allSatisfy(asciiDigit) { return false }
        if clean.contains("."), clean.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
            !$0.isEmpty && $0.utf8.count <= 3 && $0.utf8.allSatisfy(asciiLetter)
        }) { return false }
        return !abbreviations.contains(clean.lowercased())
    }

    private static func capitalizeFollower(_ words: [String], at index: Int) -> String? {
        let token = words[index]
        let rest = token.drop(while: { "\"“".contains($0) })
        let lead = token[..<rest.startIndex]
        let noClose = trimEnd(rest, proseClosers)
        let core = noClose.hasSuffix(".") && !noClose.dropLast().contains(".") ? noClose.dropLast() : noClose
        guard lowercaseProse(core), core != "etc", core != "vs", !cliCommands.contains(String(core)) else { return nil }
        if core == "git" || core == "cargo", index + 1 < words.count {
            let arg = words[index + 1]
            if arg.hasPrefix("-") || cliSubcommands.contains(arg) { return nil }
        }
        return lead + core.prefix(1).uppercased() + core.dropFirst() + rest[core.endIndex...]
    }

    private static func trimEnd(_ word: Substring, _ chars: String) -> Substring {
        guard let last = word.lastIndex(where: { !chars.contains($0) }) else { return word.prefix(0) }
        return word[...last]
    }
}

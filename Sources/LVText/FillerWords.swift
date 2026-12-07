import Foundation

/// English hesitation removal ported from Hex's src/dictation/filler_words.rs.
public enum FillerWords {
    private static let fillers = ["um", "umm", "uh", "uhh", "erm", "er", "ah"].map(Array.init)

    public static func remove(from text: String) -> String {
        let chars = Array(text)
        var out = ""
        var removed = false
        var capitalize = false
        var index = 0

        func trimEnd(comma: Bool = false) {
            while let last = out.last, isSpace(last) || (comma && last == ",") {
                out.removeLast()
            }
        }
        func sentenceStart() -> Bool {
            out.last.map { ".!?\n".contains($0) } ?? true
        }
        func skipSpaces() {
            while index < chars.count, isSpace(chars[index]) { index += 1 }
        }

        while index < chars.count {
            if let end = fillerEnd(chars, at: index) {
                trimEnd()
                if !removed { capitalize = chars[index].isUppercase && sentenceStart() }
                index = end
                skipSpaces()
                if index < chars.count, ",…".contains(chars[index]) {
                    index += 1
                } else if chars[index...].starts(with: ["." as Character, ".", "."]) {
                    index += 3
                }
                skipSpaces()
                removed = true
                continue
            }
            let char = chars[index]
            index += 1
            if removed {
                if isSpace(char) { continue }
                if char.isNewline {
                    removed = false
                    capitalize = false
                    out.append(char)
                    continue
                }
                if ".!?,".contains(char), sentenceStart() { continue }
                removed = false
                let closing = ".,;:!?)]}”’…".contains(char)
                    || (char == "\"" && (index == chars.count || !isAlphanumeric(chars[index])))
                if closing {
                    trimEnd(comma: true)
                    capitalize = false
                } else {
                    if needsSpace(out) { out.append(" ") }
                    if capitalize {
                        out += char.uppercased()
                        capitalize = false
                        continue
                    }
                }
            }
            out.append(char)
        }
        if removed { trimEnd(comma: true) }
        return out
    }

    private static func fillerEnd(_ chars: [Character], at start: Int) -> Int? {
        guard start == 0 || !joinsWord(chars[start - 1]) else { return nil }
        for filler in fillers {
            let end = start + filler.count
            guard end <= chars.count, end == chars.count || !joinsWord(chars[end]) else { continue }
            if filler.indices.allSatisfy({ offset in
                chars[start + offset] == filler[offset]
                    || (offset == 0 && String(chars[start]) == filler[0].uppercased())
            }) {
                return end
            }
        }
        return nil
    }

    private static func isAlphanumeric(_ char: Character) -> Bool { char.isLetter || char.isNumber }

    private static func joinsWord(_ char: Character) -> Bool {
        isAlphanumeric(char) || "-'’".contains(char)
    }

    private static func isSpace(_ char: Character) -> Bool { char.isWhitespace && !char.isNewline }

    private static func needsSpace(_ out: String) -> Bool {
        guard let last = out.last, !"\n([{“‘".contains(last) else { return false }
        if last == "\"" { return out.dropLast().last.map { !$0.isWhitespace } ?? false }
        return true
    }
}

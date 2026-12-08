import Foundation

/// Inverse text normalization for common spoken numbers.
///
/// - Cardinals: "twenty five" -> `25`, "two thousand twenty four" -> `2024`,
///   "fifty thousand" -> `50,000`, "three point one four" -> `3.14`.
/// - Ordinals: "twenty first" -> `21st`, "tenth" -> `10th`; "June first" -> `June 1st`.
/// - Percentages and currency: "fifty percent" -> `50%`, "twenty dollars and fifty cents" -> `$20.50`.
/// - Times after a time preposition or before am/pm: "at three thirty" -> `at 3:30`,
///   "three pm" -> `3 PM`. Years: "nineteen eighty four" -> `1984`.
/// - Runs of three or more digits: "five five five one two" -> `55512`.
///
/// Idioms are protected: a lone number below ten ("one of", "two of us") and an ordinal below
/// tenth ("first of all") stay words unless a unit, month or option says otherwise, and
/// "a hundred" / "a thousand" stay words unless followed by percent, currency or more numbers.
public enum SpokenNumbers {
    public struct Options: Sendable, Equatable {
        /// Convert lone numbers below ten ("five" -> "5").
        public var convertSmallStandalone: Bool
        /// Convert "a hundred percent" -> "100%".
        public var convertAHundredPercent: Bool
        public init(convertSmallStandalone: Bool = false, convertAHundredPercent: Bool = true) {
            self.convertSmallStandalone = convertSmallStandalone
            self.convertAHundredPercent = convertAHundredPercent
        }
    }

    public static func normalize(_ text: String, options: Options = Options()) -> String {
        TextPieces.render(TextPieces.tidy(normalize(TextPieces.tokenize(text), options: options)))
    }

    // MARK: - Vocabulary

    enum Category: Equatable {
        case unit(Int) // 0...9
        case teen(Int) // 10...19
        case tens(Int) // 20, 30, ... 90
        case hundred
        case scale(Int)
    }

    static let cardinals: [String: Category] = [
        "zero": .unit(0), "one": .unit(1), "two": .unit(2), "three": .unit(3), "four": .unit(4), "five": .unit(5),
        "six": .unit(6), "seven": .unit(7), "eight": .unit(8), "nine": .unit(9), "ten": .teen(10), "eleven": .teen(11),
        "twelve": .teen(12), "thirteen": .teen(13), "fourteen": .teen(14), "fifteen": .teen(15), "sixteen": .teen(16),
        "seventeen": .teen(17), "eighteen": .teen(18), "nineteen": .teen(19), "twenty": .tens(20), "thirty": .tens(30),
        "forty": .tens(40), "fifty": .tens(50), "sixty": .tens(60), "seventy": .tens(70), "eighty": .tens(80),
        "ninety": .tens(90), "hundred": .hundred, "thousand": .scale(1_000), "million": .scale(1_000_000),
        "billion": .scale(1_000_000_000), "trillion": .scale(1_000_000_000_000),
    ]

    static let ordinals: [String: Category] = [
        "first": .unit(1), "second": .unit(2), "third": .unit(3), "fourth": .unit(4), "fifth": .unit(5),
        "sixth": .unit(6), "seventh": .unit(7), "eighth": .unit(8), "ninth": .unit(9), "tenth": .teen(10),
        "eleventh": .teen(11), "twelfth": .teen(12), "thirteenth": .teen(13), "fourteenth": .teen(14),
        "fifteenth": .teen(15), "sixteenth": .teen(16), "seventeenth": .teen(17), "eighteenth": .teen(18),
        "nineteenth": .teen(19), "twentieth": .tens(20), "thirtieth": .tens(30), "fortieth": .tens(40),
        "fiftieth": .tens(50), "sixtieth": .tens(60), "seventieth": .tens(70), "eightieth": .tens(80),
        "ninetieth": .tens(90), "hundredth": .hundred, "thousandth": .scale(1_000), "millionth": .scale(1_000_000),
        "billionth": .scale(1_000_000_000),
    ]

    static let months: Set<String> = [
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october",
        "november", "december", "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
    ]

    static let timePrepositions: Set<String> = [
        "at", "by", "until", "till", "til", "around", "from", "before", "after", "since", "it's", "about",
    ]

    static let currencies: [String: String] = ["dollars": "$", "dollar": "$", "bucks": "$", "euros": "€", "euro": "€"]
    static let meridiems: [String: String] = ["am": "AM", "a.m": "AM", "pm": "PM", "p.m": "PM"]

    static func isNumberWord(_ key: String) -> Bool { cardinals[key] != nil || ordinals[key] != nil }

    // The numbers-only exemption in Hex’s src/dictation/numbers.rs.
    static func isNumbersOnly(_ text: String) -> Bool {
        let joiners: Set<String> = ["and", "point", "minus", "negative"]
        var found = false
        for token in text.split(whereSeparator: { $0.isWhitespace || $0 == "-" }) {
            let word = token.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).lowercased()
            if word.isEmpty { continue }
            if cardinals[word] != nil || word.allSatisfy({ $0.isASCII && ($0.isNumber || ".,".contains($0)) }) {
                found = true
            } else if !joiners.contains(word) {
                return false
            }
        }
        return found
    }

    // MARK: - Normalize

    static func normalize(_ input: [Piece], options: Options) -> [Piece] {
        let p = expandHyphenated(input)
        var out: [Piece] = []
        var i = 0
        while i < p.count {
            if p[i].isWord, let run = ambiguousRun(p, at: i) {
                if let replacement = run.replacement {
                    out.append(.word(replacement, glueLeft: p[i].glueLeft, glueRight: p[run.end - 1].glueRight))
                } else {
                    out.append(contentsOf: p[i..<run.end])
                }
                i = run.end
                continue
            }
            guard p[i].isWord, let (text, end) = parse(p, at: i, out: out, options: options) else {
                out.append(p[i])
                i += 1
                continue
            }
            out.append(.word(text, glueLeft: p[i].glueLeft, glueRight: p[end - 1].glueRight))
            i = end
        }
        return out
    }

    /// "twenty-five" -> "twenty" "five" when every part is a number word.
    static func expandHyphenated(_ input: [Piece]) -> [Piece] {
        var out: [Piece] = []
        for piece in input {
            guard piece.isWord, piece.text.contains("-") else {
                out.append(piece)
                continue
            }
            let parts = piece.text.split(separator: "-").map(String.init)
            if parts.count > 1, parts.allSatisfy({ isNumberWord($0.lowercased()) }) {
                for (n, part) in parts.enumerated() {
                    out.append(.word(part, glueLeft: n == 0 ? piece.glueLeft : false, glueRight: n == parts.count - 1 ? piece.glueRight : false))
                }
            } else {
                out.append(piece)
            }
        }
        return out
    }

    /// The replacement text and end index for a number starting at `p[i]`, or `nil`.
    static func parse(_ p: [Piece], at i: Int, out: [Piece], options: Options) -> (String, Int)? {
        func key(_ j: Int) -> String? { j < p.count && p[j].isWord ? p[j].key : nil }
        let previous: Piece? = out.last
        let previousKey = previous.flatMap { $0.isWord ? $0.key : nil }
        let afterMonth = previous.map { $0.isWord && months.contains($0.key) && $0.text.first?.isUppercase == true } ?? false

        if let time = parseTime(p, at: i, previousKey: previousKey) { return time }

        // A numeric literal from the recognizer only gains a suffix ("25 percent" -> "25%").
        if let literal = key(i), isNumericLiteral(literal) {
            if let suffixed = applySuffix(p[i].text, at: i + 1, p: p, standalone: i == 0) { return suffixed }
            return nil
        }

        guard let number = parseCardinal(p, at: i) else { return nil }
        var text = number.formatted
        let end = number.end
        if !number.ordinal, let suffixed = applySuffix(text, at: end, p: p, standalone: i == 0) {
            if number.usedArticle, number.wordCount == 1, !options.convertAHundredPercent, key(end) == "percent" {
                return nil
            }
            return suffixed
        }
        // "three p.m." -> "3 PM"
        if !number.ordinal, !number.usedArticle, let meridiem = key(end).flatMap({ meridiems[$0] }),
           number.value >= 1, number.value <= 12, number.decimal == nil {
            return (text + " " + meridiem, skipMeridiemPeriod(p, after: end + 1))
        }
        if number.usedArticle && number.wordCount == 1 { return nil } // "a hundred times"
        let small = number.wordCount == 1 && number.value < 10 && number.decimal == nil
        if small && !afterMonth && !options.convertSmallStandalone { return nil }
        if number.ordinal {
            text = format(number.value) + ordinalSuffix(number.value)
        }
        return (text, end)
    }

    // MARK: - Cardinals

    struct Cardinal {
        var value: Int
        var decimal: String?
        var end: Int
        var ordinal: Bool
        /// Number words consumed, excluding a leading "a" and "and".
        var wordCount: Int
        var usedArticle: Bool

        var formatted: String {
            let base = SpokenNumbers.format(value)
            guard let decimal else { return base }
            return base + "." + decimal
        }
    }

    enum Last { case none, unit, teen, tens, hundred, scale }

    static func parseCardinal(_ p: [Piece], at start: Int) -> Cardinal? {
        func key(_ j: Int) -> String? { j < p.count && p[j].isWord ? p[j].key : nil }
        var j = start
        var total = 0
        var current = 0
        var last = Last.none
        var lastScale = Int.max
        var usedArticle = false
        var count = 0
        var ordinal = false

        if key(j) == "a", let n = key(j + 1), let c = cardinals[n] ?? ordinals[n], c == .hundred || isScale(c) {
            current = 1
            last = .unit
            usedArticle = true
            j += 1
        }
        loop: while let word = key(j) {
            if word == "and" {
                // "one hundred and five"
                guard last == .hundred || last == .scale, let n = key(j + 1), let c = cardinals[n] ?? ordinals[n] else { break }
                switch c {
                case .unit(let v) where v > 0: j += 1; continue loop
                case .teen, .tens: j += 1; continue loop
                default: break loop
                }
            }
            let isOrdinal = ordinals[word] != nil
            guard let category = cardinals[word] ?? ordinals[word] else { break }
            switch category {
            case .unit(let v):
                if v == 0 {
                    guard last == .none else { break loop }
                    count += 1
                    j += 1
                    if isOrdinal { ordinal = true }
                    break loop
                }
                guard [.none, .tens, .hundred, .scale].contains(last) else { break loop }
                current += v
                last = .unit
            case .teen(let v):
                guard [.none, .hundred, .scale].contains(last) else { break loop }
                current += v
                last = .teen
            case .tens(let v):
                guard [.none, .hundred, .scale].contains(last) else { break loop }
                current += v
                last = .tens
            case .hundred:
                guard [.unit, .teen, .tens].contains(last), current > 0, current < 100 else { break loop }
                current *= 100
                last = .hundred
            case .scale(let s):
                guard last != .none, current > 0, s < lastScale else { break loop }
                total += current * s
                current = 0
                lastScale = s
                last = .scale
            }
            count += 1
            j += 1
            if isOrdinal {
                ordinal = true
                break
            }
        }
        guard count > 0 else { return nil }
        var decimal: String?
        if !ordinal, key(j) == "point" {
            var digits = ""
            var k = j + 1
            while let w = key(k), case .unit(let d)? = cardinals[w] {
                digits += String(d)
                k += 1
            }
            if !digits.isEmpty {
                decimal = digits
                j = k
                count += 1
            }
        }
        return Cardinal(value: total + current, decimal: decimal, end: j, ordinal: ordinal, wordCount: count, usedArticle: usedArticle)
    }

    static func isScale(_ c: Category) -> Bool {
        if case .scale = c { return true }
        return false
    }

    // MARK: - Suffixes

    /// Percent and currency after a number at `index`.
    static func applySuffix(_ text: String, at index: Int, p: [Piece], standalone: Bool) -> (String, Int)? {
        func key(_ j: Int) -> String? { j < p.count && p[j].isWord ? p[j].key : nil }
        if key(index) == "percent" { return (text + "%", index + 1) }
        if key(index) == "per", key(index + 1) == "cent" { return (text + "%", index + 2) }
        if key(index) == "k", !text.contains(".") { return (text + "k", index + 1) }
        // In prose, "pounds" can be a weight. A standalone amount can be written as currency.
        let symbol = key(index).flatMap { unit in
            if standalone, key(index + 1) == nil, unit == "pounds" { return "£" }
            return currencies[unit]
        }
        if let symbol {
            if !text.contains("."), UInt128(text.replacingOccurrences(of: ",", with: "")) == nil { return nil }
            var end = index + 1
            var amount = text
            // "twenty dollars and fifty cents" -> "$20.50"
            if !text.contains("."), key(end) == "and", let cents = parseCardinal(p, at: end + 1), !cents.ordinal,
               cents.decimal == nil, cents.value < 100, let unit = key(cents.end), unit == "cents" || unit == "cent" {
                amount += "." + (cents.value < 10 ? "0" : "") + String(cents.value)
                end = cents.end + 1
            }
            return (symbol + amount, end)
        }
        return nil
    }

    static func isNumericLiteral(_ word: String) -> Bool {
        word.first?.isASCII == true && word.first?.isNumber == true
            && word.allSatisfy { ($0.isASCII && $0.isNumber) || $0 == "," || $0 == "." }
    }

    /// Skips the "." of "p.m." when the sentence continues in lowercase.
    static func skipMeridiemPeriod(_ p: [Piece], after index: Int) -> Int {
        guard index < p.count, p[index].kind == .punct, p[index].text == "." else { return index }
        if index + 1 < p.count, p[index + 1].isWord, TextPieces.isPlainLowercase(p[index + 1].text) { return index + 1 }
        return index
    }

    // MARK: - Times, years, digit runs

    static func parseTime(_ p: [Piece], at i: Int, previousKey: String?) -> (String, Int)? {
        func key(_ j: Int) -> String? { j < p.count && p[j].isWord ? p[j].key : nil }
        guard let h = key(i), let hourCategory = cardinals[h] else { return nil }
        let hour: Int
        switch hourCategory {
        case .unit(let v) where v >= 1: hour = v
        case .teen(let v) where v <= 12: hour = v
        default: return nil
        }
        var j = i + 1
        if key(j) == "o'clock" { return ("\(hour):00", j + 1) }
        var minutes: String?
        if key(j) == "oh", let m = key(j + 1), case .unit(let v)? = cardinals[m], v > 0 {
            minutes = "0\(v)"
            j += 2
        } else if let m = key(j), let c = cardinals[m] {
            switch c {
            case .tens(let t) where t <= 50:
                if let u = key(j + 1), case .unit(let v)? = cardinals[u], v > 0 {
                    minutes = String(t + v)
                    j += 2
                } else {
                    minutes = String(t)
                    j += 1
                }
            case .teen(let t):
                minutes = String(t)
                j += 1
            default: break
            }
        }
        let meridiem = key(j).flatMap { meridiems[$0] }
        if let minutes {
            // Not a time when a scale or unit follows ("three twenty thousand", "two twenty dollar").
            if let next = key(j), cardinals[next] != nil || currencies[next] != nil || next == "percent" { return nil }
            guard meridiem != nil || previousKey.map(timePrepositions.contains) == true else { return nil }
            var text = "\(hour):\(minutes)"
            if let meridiem {
                text += " " + meridiem
                j = skipMeridiemPeriod(p, after: j + 1)
            }
            return (text, j)
        }
        return nil
    }

    /// Hex’s number tagger supplies span boundaries. With only words to go on, require
    /// context for combining two complete numbers or a count into one value.
    static func ambiguousRun(_ p: [Piece], at i: Int) -> (replacement: String?, end: Int)? {
        let previous = i > 0 && p[i - 1].isWord ? p[i - 1].key : ""
        if let (year, end) = parseYear(p, at: i) {
            let next = end < p.count && p[end].isWord ? p[end].key : ""
            let yearContext = ["in", "since", "until", "before", "after", "from", "year"].contains(previous)
            let calendarTail = ["was", "is", "will", "and", "to", "through"].contains(next)
            let standalone = i == 0 && next.isEmpty
            return (standalone || (yearContext && (next.isEmpty || calendarTail)) ? year : nil, end)
        }
        // Keep a repeated single-digit prefix before a bare "hundred" intact.
        if i + 2 < p.count, p[i + 1].key == p[i].key, p[i + 2].key == "hundred",
           case .unit? = cardinals[p[i].key], i + 3 == p.count || !p[i + 3].isWord {
            return (nil, i + 3)
        }
        if let (digits, end) = parseDigitRun(p, at: i) {
            let knownIdentifier = ["call", "phone", "dial", "code", "pin", "extension", "number"].contains(previous)
            return (knownIdentifier ? digits : nil, end)
        }
        return nil
    }

    static func parseYear(_ p: [Piece], at i: Int) -> (String, Int)? {
        func key(_ j: Int) -> String? { j < p.count && p[j].isWord ? p[j].key : nil }
        guard let f = key(i), let first = cardinals[f] else { return nil }
        let century: Int
        switch first {
        case .teen(let v) where v >= 13: century = v
        case .tens(20): century = 20
        default: return nil
        }
        var j = i + 1
        let rest: Int
        if key(j) == "oh", let u = key(j + 1), case .unit(let v)? = cardinals[u], v > 0 {
            rest = v
            j += 2
        } else if let s = key(j), let c = cardinals[s] {
            switch c {
            case .teen(let v):
                rest = v
                j += 1
            case .tens(let t):
                if let u = key(j + 1), case .unit(let v)? = cardinals[u], v > 0 {
                    rest = t + v
                    j += 2
                } else {
                    rest = t
                    j += 1
                }
            default: return nil
            }
        } else {
            return nil
        }
        if let next = key(j), cardinals[next] != nil || ordinals[next] != nil { return nil }
        return (String(century * 100 + rest), j)
    }

    /// Three or more single digits in a row ("five five five") become one digit string.
    static func parseDigitRun(_ p: [Piece], at i: Int) -> (String, Int)? {
        func digit(_ j: Int) -> Int? {
            guard j < p.count, p[j].isWord, case .unit(let v)? = cardinals[p[j].key] else { return nil }
            return v
        }
        var j = i
        var digits = ""
        while let d = digit(j) {
            digits += String(d)
            j += 1
        }
        guard digits.count >= 3 else { return nil }
        if j < p.count, p[j].isWord, let c = cardinals[p[j].key] ?? ordinals[p[j].key], c == .hundred || isScale(c) { return nil }
        return (digits, j)
    }

    // MARK: - Formatting

    /// Digits, grouped with commas from 10,000 up (so years and 4-digit amounts stay intact).
    static func format(_ value: Int) -> String {
        let raw = String(value)
        guard value >= 10_000 else { return raw }
        var out = ""
        for (n, ch) in raw.enumerated() {
            if n > 0, (raw.count - n) % 3 == 0 { out.append(",") }
            out.append(ch)
        }
        return out
    }

    static func ordinalSuffix(_ value: Int) -> String {
        let lastTwo = value % 100
        if (11...13).contains(lastTwo) { return "th" }
        switch value % 10 {
        case 1: return "st"
        case 2: return "nd"
        case 3: return "rd"
        default: return "th"
        }
    }
}

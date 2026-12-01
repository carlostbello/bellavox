import Foundation
import LVCore

/// RFC 4180 CSV import and export for the vocabulary.
///
/// Columns: `Spell as`, `Misheard as`. Several misheard phrases share one cell, separated by `;`.
/// Import accepts a header in any column order (also `replacement` / `heard` / `spoken` /
/// `aliases` style names), a file without a header (spell-as first), LF or CRLF line endings,
/// a UTF-8 byte order mark, quoted fields with embedded commas, quotes and line breaks.
public enum VocabularyCSV {
    public static let spellAsHeader = "Spell as"
    public static let misheardAsHeader = "Misheard as"
    public static let aliasSeparator: Character = ";"

    public struct ImportResult: Sendable, Equatable {
        public var entries: [DictionaryEntry]
        /// 1-based record numbers (header included) that had no "Spell as" value.
        public var skippedRows: [Int]
        public init(entries: [DictionaryEntry], skippedRows: [Int]) {
            self.entries = entries
            self.skippedRows = skippedRows
        }
    }

    public enum ImportError: Error, Sendable, Equatable {
        /// A quoted field was still open at the end of the input.
        case unterminatedQuote(record: Int)
    }

    // MARK: - Export

    public static func export(_ entries: [DictionaryEntry]) -> String {
        var lines = [[spellAsHeader, misheardAsHeader].map(escape).joined(separator: ",")]
        for entry in entries {
            let misheard = entry.misheardAs.joined(separator: "\(aliasSeparator) ")
            lines.append([entry.replacement, misheard].map(escape).joined(separator: ","))
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// Quotes a field when it contains a comma, quote, line break or edge whitespace.
    static func escape(_ field: String) -> String {
        let needsQuotes = field.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" || $0 == "\r\n" })
            || field.first?.isWhitespace == true || field.last?.isWhitespace == true
        guard needsQuotes else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    // MARK: - Import

    public static func parseEntries(_ csv: String) throws -> ImportResult {
        let records = try parse(csv)
        guard let first = records.first else { return ImportResult(entries: [], skippedRows: []) }

        var spellColumn = 0
        var misheardColumn: Int? = 1
        var body = records[...]
        var recordOffset = 1
        if let header = headerColumns(first) {
            spellColumn = header.spell
            misheardColumn = header.misheard
            body = records.dropFirst()
            recordOffset = 2
        }

        var entries: [DictionaryEntry] = []
        var skipped: [Int] = []
        for (n, record) in body.enumerated() {
            if record.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) { continue }
            let spell = spellColumn < record.count ? record[spellColumn].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            guard !spell.isEmpty else {
                skipped.append(n + recordOffset)
                continue
            }
            var misheard: [String] = []
            if let column = misheardColumn, column < record.count {
                misheard = record[column].split(separator: aliasSeparator)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            }
            entries.append(DictionaryEntry(spellAs: spell, misheardAs: misheard))
        }
        return ImportResult(entries: entries, skippedRows: skipped)
    }

    static let spellNames: Set<String> = ["spell as", "spellas", "spell_as", "replacement", "replace with", "word", "term", "correct", "written"]
    static let misheardNames: Set<String> = ["misheard as", "misheardas", "misheard_as", "heard", "spoken", "aliases", "alias", "sounds like", "misheard"]

    static func headerColumns(_ record: [String]) -> (spell: Int, misheard: Int?)? {
        let names = record.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard let spell = names.firstIndex(where: spellNames.contains) else { return nil }
        return (spell, names.firstIndex(where: misheardNames.contains))
    }

    /// Adds imported entries that are not already present (same spelling and misheard phrases,
    /// compared case-insensitively). Existing entries and their order are kept.
    public static func merge(_ existing: [DictionaryEntry], with imported: [DictionaryEntry]) -> [DictionaryEntry] {
        func signature(_ e: DictionaryEntry) -> String {
            ([e.replacement.lowercased()] + e.misheardAs.map { $0.lowercased() }.sorted()).joined(separator: "\u{1F}")
        }
        var seen = Set(existing.map(signature))
        var out = existing
        for entry in imported where seen.insert(signature(entry)).inserted {
            out.append(entry)
        }
        return out
    }

    // MARK: - RFC 4180

    /// Splits CSV text into records of fields.
    static func parse(_ csv: String) throws -> [[String]] {
        var records: [[String]] = []
        var record: [String] = []
        var field = ""
        var inQuotes = false
        var fieldStarted = false
        var chars = csv.unicodeScalars[...]
        if chars.first == "\u{FEFF}" { chars = chars.dropFirst() }
        var iterator = chars.makeIterator()
        var pending: Unicode.Scalar? = iterator.next()

        func endRecord() {
            record.append(field)
            records.append(record)
            record = []
            field = ""
            fieldStarted = false
        }

        while let c = pending {
            pending = iterator.next()
            if inQuotes {
                if c == "\"" {
                    if pending == "\"" {
                        field.unicodeScalars.append("\"")
                        pending = iterator.next()
                    } else {
                        inQuotes = false
                    }
                } else {
                    field.unicodeScalars.append(c)
                }
                continue
            }
            switch c {
            case "\"" where !fieldStarted || field.isEmpty:
                inQuotes = true
                fieldStarted = true
            case ",":
                record.append(field)
                field = ""
                fieldStarted = false
            case "\r":
                if pending == "\n" { pending = iterator.next() }
                endRecord()
            case "\n":
                endRecord()
            default:
                field.unicodeScalars.append(c)
                fieldStarted = true
            }
        }
        if inQuotes { throw ImportError.unterminatedQuote(record: records.count + 1) }
        if fieldStarted || !field.isEmpty || !record.isEmpty { endRecord() }
        return records
    }
}

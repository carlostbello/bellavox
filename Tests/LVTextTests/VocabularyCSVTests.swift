import Foundation
import LVCore
import Testing
@testable import LVText

@Suite struct VocabularyCSVTests {
    @Test func exportsHeaderAndQuotesWhenNeeded() {
        let entries = [
            DictionaryEntry(spellAs: "OpenAI", misheardAs: ["open ai", "open eye"]),
            DictionaryEntry(spellAs: "Smith, Jr.", misheardAs: []),
            DictionaryEntry(spellAs: "say \"hi\"", misheardAs: ["say hi"]),
            DictionaryEntry(spellAs: "two\nlines", misheardAs: [" padded "]),
        ]
        let csv = VocabularyCSV.export(entries)
        let lines = csv.components(separatedBy: "\r\n")
        #expect(lines[0] == "Spell as,Misheard as")
        #expect(lines[1] == "OpenAI,open ai; open eye")
        #expect(lines[2] == "\"Smith, Jr.\",")
        #expect(lines[3] == "\"say \"\"hi\"\"\",say hi")
        #expect(csv.contains("\"two\nlines\",padded\r\n"))
        #expect(csv.hasSuffix("\r\n"))
    }

    @Test func roundTrips() throws {
        let entries = [
            DictionaryEntry(spellAs: "OpenAI", misheardAs: ["open ai", "open eye"]),
            DictionaryEntry(spellAs: "Smith, Jr.", misheardAs: ["smith junior"]),
            DictionaryEntry(spellAs: "say \"hi\"", misheardAs: []),
            DictionaryEntry(spellAs: "two\r\nlines", misheardAs: ["x"]),
        ]
        let result = try VocabularyCSV.parseEntries(VocabularyCSV.export(entries))
        #expect(result.skippedRows.isEmpty)
        #expect(result.entries.map(\.spellAs) == entries.map(\.spellAs))
        #expect(result.entries.map(\.misheardAs) == entries.map(\.misheardAs))
    }

    @Test func importsFlexibleHeadersInAnyOrder() throws {
        let csv = "heard,replacement\nopen ai,OpenAI\nkube;k eight s,Kubernetes\n"
        let result = try VocabularyCSV.parseEntries(csv)
        #expect(result.entries.count == 2)
        #expect(result.entries[0].spellAs == "OpenAI")
        #expect(result.entries[0].heard == "open ai")
        #expect(result.entries[1].misheardAs == ["kube", "k eight s"])
        #expect(result.entries[1].aliases == ["k eight s"])
    }

    @Test func importsWithoutHeaderAndSpellOnlyRows() throws {
        let result = try VocabularyCSV.parseEntries("Anthropic\nOpenAI,open ai")
        #expect(result.entries.map(\.spellAs) == ["Anthropic", "OpenAI"])
        #expect(result.entries[0].misheardAs.isEmpty)
    }

    @Test func handlesBOMCRLFBlankLinesAndSkippedRows() throws {
        let csv = "\u{FEFF}Spell as,Misheard as\r\n\r\nOpenAI,open ai\r\n,orphan\r\n  ,  \r\nLast,\"a, b\";c"
        let result = try VocabularyCSV.parseEntries(csv)
        #expect(result.entries.map(\.spellAs) == ["OpenAI", "Last"])
        #expect(result.entries[1].misheardAs == ["a, b", "c"])
        #expect(result.skippedRows == [4])
    }

    @Test func rfc4180Parser() throws {
        #expect(try VocabularyCSV.parse("a,b\r\nc,d") == [["a", "b"], ["c", "d"]])
        #expect(try VocabularyCSV.parse("\"a,1\",\"he said \"\"x\"\"\"\n") == [["a,1", "he said \"x\""]])
        #expect(try VocabularyCSV.parse("\"multi\nline\",z") == [["multi\nline", "z"]])
        #expect(try VocabularyCSV.parse("a,,c,") == [["a", "", "c", ""]])
        #expect(try VocabularyCSV.parse("") == [])
        #expect(throws: VocabularyCSV.ImportError.self) { try VocabularyCSV.parse("\"open") }
    }

    @Test func emptyInputYieldsNothing() throws {
        #expect(try VocabularyCSV.parseEntries("") == VocabularyCSV.ImportResult(entries: [], skippedRows: []))
        #expect(try VocabularyCSV.parseEntries("Spell as,Misheard as\r\n").entries.isEmpty)
    }

    @Test func mergeSkipsDuplicatesCaseInsensitively() {
        let existing = [DictionaryEntry(spellAs: "OpenAI", misheardAs: ["open ai"])]
        let imported = [
            DictionaryEntry(spellAs: "openai", misheardAs: ["Open AI"]),
            DictionaryEntry(spellAs: "OpenAI", misheardAs: ["open eye"]),
            DictionaryEntry(spellAs: "Kubernetes", misheardAs: []),
            DictionaryEntry(spellAs: "Kubernetes", misheardAs: []),
        ]
        let merged = VocabularyCSV.merge(existing, with: imported)
        #expect(merged.count == 3)
        #expect(merged[0].id == existing[0].id)
        #expect(merged.map(\.spellAs) == ["OpenAI", "OpenAI", "Kubernetes"])
    }
}

import LVCore
import Testing
@testable import LVText

// Hex src/dictation/correction_terms.rs and correction_watch.rs.
struct HexLearnedVocabularyTests {
    @Test(arguments: [
        ("please talk to rowan ak tomorrow", "talk to rowan ak", "please talk to Raunak tomorrow", ["Raunak"]),
        ("Subject: plan. talk to rowan ak before friday.", "talk to rowan ak", "Subject: plan. talk to Raunak before friday.", ["Raunak"]),
        ("hey, my name is rowan", "hey, my name", "Hello, my name is Rowan", []),
        ("send it to rowan ak now", "send it to rowan ak now", "send it to rowan ack now", []),
        ("rowan said hello", "rowan said hello", "Rowan said hello", []),
        ("we use opencode daily, gpt4 now, iphone here, and nasa too", "we use opencode daily, gpt4 now, iphone here, and nasa too",
         "we use OpenCode daily, GPT4 now, iPhone here, and NASA too", ["OpenCode", "GPT4", "iPhone", "NASA"]),
        ("ask rowan ak about the api", "ask rowan ak about the api", "ask Raunak Chowdhuri about the api", ["Raunak Chowdhuri"]),
        ("one two three four five six seven eight nine ten", "one two three four five six seven eight nine ten",
         "one Kappa beta gamma delta epsilon zeta eta theta iota", []),
        ("one two three four five six seven eight nine ten eleven twelve", "one two three four five six seven eight nine ten eleven twelve",
         "one Alpha three Bravo five Charlie seven Delta nine Echo eleven Foxtrot", ["Alpha", "Bravo", "Charlie", "Delta", "Echo"]),
        ("rowan ak said hi and rowan ak said hi", "rowan ak said hi", "rowan ak said hi and Raunak said hi", ["Raunak"]),
        ("got rowan ak", "rowan ak", "got Raunak", ["Raunak"]),
        ("so im going", "im", "so I'm going", []),
        ("talk to o brien soon", "o brien", "talk to O'Brien soon", ["O'Brien"]),
        ("got ok, wrote a book", "ok", "got AGY, wrote a book", ["AGY"]),
        ("我用了agy，没错。", "用了agy", "我用了AGY，没错。", ["AGY"]),
        ("and Rowan is here", "Rowan", "and Raunak Rowan is here", []),
        ("and Rowan is here", "Rowan", "and is here", []),
    ] as [(String, String, String, [String])])
    func readsOnlyNameReplacementsInThePaste(baseline: String, inserted: String, edited: String, expected: [String]) {
        #expect(LearnedVocabulary.terms(baseline: baseline, inserted: inserted, edited: edited) == expected)
    }

    @Test func ignoresKnownTermsAndTooLongFields() {
        let known = [DictionaryEntry(spellAs: "raunak"), DictionaryEntry(spellAs: "Someone", misheardAs: ["chowdhuri"])]
        let baseline = "call rowan ak, then rowan ch, then rowan q for me today"
        #expect(LearnedVocabulary.terms(baseline: baseline, inserted: baseline,
                                        edited: "call Raunak, then Chowdhuri, then Raunak Quinn for me today",
                                        known: known) == ["Raunak Quinn"])
        let long = String(repeating: "filler ", count: 399) + "rowan ak"
        #expect(LearnedVocabulary.terms(baseline: long, inserted: "rowan ak", edited: "got Raunak").isEmpty)
        let limit = String(repeating: "filler ", count: 398)
        #expect(LearnedVocabulary.terms(baseline: limit + "rowan ak", inserted: "rowan ak",
                                        edited: limit + "Raunak Chowdhuri Delta").isEmpty)
    }

    @Test func insertsOnlyNewTermsWithinVocabularyLimits() {
        let saved = DictionaryEntry(spellAs: "Qdrant", misheardAs: ["quadrant"])
        var entries = [saved]
        #expect(LearnedVocabulary.insert([" qdrant ", "QUADRANT", "  ", String(repeating: "X", count: 65),
                                          " Raunak   Chowdhuri ", "RAUNAK CHOWDHURI"], into: &entries) == 1)
        #expect(entries.map(\.spellAs) == ["Qdrant", "Raunak Chowdhuri"])
        #expect(entries.first == saved)
        #expect(entries.last?.misheardAs == [])
        var full = (1..<500).map { DictionaryEntry(spellAs: "Term\($0)") }
        #expect(LearnedVocabulary.insert(["OpenCode", "iPhone"], into: &full) == 1)
        #expect(full.count == 500)
        #expect(full.last?.spellAs == "OpenCode")
    }
}

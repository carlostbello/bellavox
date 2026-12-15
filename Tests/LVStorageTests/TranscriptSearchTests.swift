import Foundation
import LVCore
@testable import LVStorage
import Testing

@Suite("Transcript search: normalization, stemming, fuzzy matching")
struct TextNormalizerTests {
    @Test func foldsCaseAndDiacritics() {
        #expect(TextNormalizer.fold("Café RÉSUMÉ Ünïcode") == "cafe resume unicode")
        let tokens = TextNormalizer.tokens("Don't stop, São-Paulo 2026!")
        #expect(tokens.map(\.normalized) == ["dont", "stop", "sao", "paulo", "2026"])
    }

    @Test func tokenRangesPointIntoSource() {
        let text = "Hello, wörld"
        let tokens = TextNormalizer.tokens(text)
        #expect(tokens.map { String(text[$0.range]) } == ["Hello", "wörld"])
    }

    @Test func stemmerConflatesInflections() {
        func same(_ words: String...) -> Bool { Set(words.map(TextNormalizer.stem)).count == 1 }
        #expect(TextNormalizer.stem("meetings") == "meet")
        #expect(same("meet", "meeting", "meetings"))
        #expect(TextNormalizer.stem("running") == "run")
        #expect(TextNormalizer.stem("called") == "call")
        #expect(same("study", "studies", "studied"))
        #expect(same("make", "making"))
        #expect(same("create", "created", "creation"))
        #expect(same("deploy", "deployed", "deploying", "deployment"))
        #expect(same("happy", "happiness"))
        #expect(same("budget", "budgets"))
        // Short words and numbers are left alone.
        #expect(TextNormalizer.stem("bus") == "bus")
        #expect(TextNormalizer.stem("2026") == "2026")
        #expect(TextNormalizer.stem("status") == "status")
    }

    @Test func stopwordsAreNotIndexed() {
        #expect(TextNormalizer.terms("The cat and the hat") == ["cat", "hat"])
    }

    @Test func boundedLevenshtein() {
        #expect(TextNormalizer.boundedLevenshtein("kitten", "sitting", max: 3) == 3)
        #expect(TextNormalizer.boundedLevenshtein("kitten", "sitting", max: 2) == nil)
        #expect(TextNormalizer.boundedLevenshtein("budget", "budget", max: 1) == 0)
        #expect(TextNormalizer.boundedLevenshtein("budget", "budgit", max: 1) == 1)
        #expect(TextNormalizer.boundedLevenshtein("abc", "abcdef", max: 2) == nil)
        #expect(TextNormalizer.boundedLevenshtein("", "ab", max: 2) == 2)
    }

    @Test func fuzzyDistanceBoundsByWordLength() {
        #expect(TextNormalizer.maxEditDistance(forWordLength: 3) == 0)
        #expect(TextNormalizer.maxEditDistance(forWordLength: 4) == 1)
        #expect(TextNormalizer.maxEditDistance(forWordLength: 6) == 1)
        #expect(TextNormalizer.maxEditDistance(forWordLength: 7) == 2)
        #expect(TextNormalizer.maxEditDistance(forWordLength: 12) == 2)
    }
}

@Suite("Transcript search: BM25 ranking and filters")
struct TranscriptSearchIndexTests {
    typealias F = SearchFixtures

    @Test func bm25ScoreMatchesHandComputedValue() throws {
        let index = TranscriptSearchIndex(documents: [F.doc("apple banana"), F.doc("banana cherry"), F.doc("cherry date")])
        let hits = index.search(SearchQuery("apple"))
        #expect(hits.count == 1)
        // N = 3, df = 1, tf = 1, |d| = avgdl -> idf * (tf * (k1 + 1)) / (tf + k1) = idf.
        let idf = log(1 + (3 - 1 + 0.5) / (1 + 0.5))
        let hit = try #require(hits.first)
        #expect(abs(hit.score - idf) < 1e-9)
        #expect(hit.document.text == "apple banana")
    }

    @Test func termFrequencyAndLengthNormalizationOrderResults() {
        let index = TranscriptSearchIndex(documents: [
            F.doc("banana cherry date fig grape kiwi apple lemon mango"), // long, tf 1
            F.doc("apple apple apple banana"),                              // tf 3
            F.doc("apple banana"),                                          // short, tf 1
            F.doc("banana cherry"),                                         // no match
        ])
        let texts = index.search(SearchQuery("apple")).map(\.document.text)
        #expect(texts == ["apple apple apple banana", "apple banana", "banana cherry date fig grape kiwi apple lemon mango"])
    }

    @Test func rareTermsOutweighCommonTerms() {
        let index = TranscriptSearchIndex(documents: [
            F.doc("budget planning"), F.doc("budget forecast"), F.doc("budget kubernetes"), F.doc("budget review"),
        ])
        let top = index.search(SearchQuery("budget kubernetes")).first
        #expect(top?.document.text == "budget kubernetes")
        // Matching more query terms ranks higher.
        #expect(index.search(SearchQuery("budget kubernetes")).count == 4)
    }

    @Test func stemmedMatching() {
        let index = TranscriptSearchIndex(documents: [F.doc("We met after the meeting to discuss deployments"), F.doc("unrelated text")])
        #expect(index.search(SearchQuery("meetings")).count == 1)
        #expect(index.search(SearchQuery("deploying")).count == 1)
    }

    @Test func accentAndCaseInsensitiveMatching() {
        let index = TranscriptSearchIndex(documents: [F.doc("Send the RÉSUMÉ to the café")])
        #expect(index.search(SearchQuery("resume")).count == 1)
        #expect(index.search(SearchQuery("CAFE")).count == 1)
    }

    @Test func fuzzyMatchingToleratesMishearings() {
        let index = TranscriptSearchIndex(documents: [F.doc("we should migrate the infrastructure to kubernetes tomorrow"), F.doc("cat on the mat")])
        #expect(index.search(SearchQuery("kuburnetes")).count == 1)       // 1 substitution
        #expect(index.search(SearchQuery("kubernetis")).count == 1)       // 2 edits on the stem, long word
        #expect(index.search(SearchQuery("imfrastrukture")).count == 1)   // 2 substitutions, long word
        #expect(index.search(SearchQuery("migrat")).count == 1)       // stem match
        // Short words never fuzz.
        #expect(index.search(SearchQuery("bat")).isEmpty)
        // Too many edits for a medium word.
        #expect(index.search(SearchQuery("tomorx")).isEmpty)
    }

    @Test func exactMatchOutranksFuzzyMatch() {
        let index = TranscriptSearchIndex(documents: [F.doc("budgit review"), F.doc("budget review")])
        let hits = index.search(SearchQuery("budget"))
        #expect(hits.map(\.document.text) == ["budget review", "budgit review"])
        #expect(hits[0].score > hits[1].score)
    }

    @Test func emptyAndStopwordOnlyQueriesReturnNothing() {
        let index = TranscriptSearchIndex(meetings: F.meetings)
        #expect(index.search(SearchQuery("")).isEmpty)
        #expect(index.search(SearchQuery("the and of")).isEmpty)
        #expect(index.search(SearchQuery("budget", limit: 0)).isEmpty)
        #expect(TranscriptSearchIndex(documents: []).search(SearchQuery("budget")).isEmpty)
    }

    @Test func indexesEveryMeetingFieldAndHistory() {
        let index = TranscriptSearchIndex(meetings: F.meetings, history: [F.historyEntry])
        let kinds = Set(index.search(SearchQuery("budget", limit: 50)).map(\.kind))
        #expect(kinds == [.title, .segment, .dictation])
        #expect(index.search(SearchQuery("spreadsheet")).map(\.kind).sorted { $0.rawValue < $1.rawValue } == [.dictation, .notes])
        let chapter = index.search(SearchQuery("engineers")).first
        #expect(chapter?.kind == .chapter)
        #expect(chapter?.start == 600)

        let segment = index.search(SearchQuery("kubernetes")).first
        #expect(segment?.kind == .segment)
        #expect(segment?.meetingID == F.budgetID)
        #expect(segment?.start == 12)
        #expect(segment?.speaker == "Ana")
        #expect(segment?.document.segmentID == "microphone-192000")
        #expect(segment?.document.meetingTitle == "Quarterly budget review")
        #expect(segment?.snippet == "Let's discuss hiring for the kubernetes migration.")
    }

    @Test func filtersByMeetingSpeakerDateKindAndLimit() {
        let index = TranscriptSearchIndex(meetings: F.meetings, history: [F.historyEntry])
        let scoped = index.search(SearchQuery("budget", meetingID: F.designID))
        #expect(!scoped.isEmpty && scoped.allSatisfy { $0.meetingID == F.designID })

        let bySpeaker = index.search(SearchQuery("budget hiring cloud", speaker: "speaker 2"))
        #expect(!bySpeaker.isEmpty && bySpeaker.allSatisfy { $0.speaker == "Speaker 2" })
        #expect(index.search(SearchQuery("hiring", speaker: "ána")).map(\.speaker) == ["Ana"])

        let since = index.search(SearchQuery("budget", since: F.date("2026-11-30T00:00:00Z"), limit: 50))
        #expect(!since.isEmpty && since.allSatisfy { $0.meetingID == F.designID })
        let until = index.search(SearchQuery("budget", until: F.date("2026-11-28T23:59:59Z"), limit: 50))
        #expect(!until.isEmpty && until.allSatisfy { $0.meetingID == F.budgetID })

        #expect(index.search(SearchQuery("budget", limit: 50, kinds: [.dictation])).map(\.document.entryID) == [F.historyID])
        #expect(index.search(SearchQuery("budget", limit: 2)).count == 2)
    }

    @Test func snippetCentersOnMatchInLongText() {
        let filler = String(repeating: "lorem ipsum dolor sit amet ", count: 20)
        let text = filler + "the kubernetes migration slipped " + filler
        let hit = TranscriptSearchIndex(documents: [F.doc(text)]).search(SearchQuery("kubernetes")).first
        let snippet = hit?.snippet ?? ""
        #expect(snippet.contains("kubernetes"))
        #expect(snippet.hasPrefix("…") && snippet.hasSuffix("…"))
        #expect(snippet.count <= TranscriptSearchIndex.snippetLength + 2)
        #expect(!snippet.contains("\n"))
    }

    @Test func tiesBreakByNewestFirst() {
        let index = TranscriptSearchIndex(documents: [
            F.doc("budget", date: F.date("2026-01-01T00:00:00Z")),
            F.doc("budget", date: F.date("2026-06-01T00:00:00Z")),
        ])
        #expect(index.search(SearchQuery("budget")).map(\.document.date) == [F.date("2026-06-01T00:00:00Z"), F.date("2026-01-01T00:00:00Z")])
    }
}

@Suite("Transcript search: date filters")
struct SearchDateParserTests {
    typealias F = SearchFixtures

    func parse(_ s: String, _ bound: SearchDateParser.Bound = .lower) -> Date? {
        SearchDateParser.parse(s, bound: bound, now: F.fixtureNow, calendar: F.utc)
    }

    @Test func namedDays() {
        #expect(parse("today") == F.date("2026-12-01T00:00:00Z"))
        #expect(parse("TODAY", .upper) == F.date("2026-12-02T00:00:00Z").addingTimeInterval(-0.001))
        #expect(parse("yesterday") == F.date("2026-11-30T00:00:00Z"))
        #expect(parse("yesterday", .upper) == F.date("2026-12-01T00:00:00Z").addingTimeInterval(-0.001))
        #expect(parse("now") == F.fixtureNow)
    }

    @Test func relativeDurations() {
        #expect(parse("7d") == F.fixtureNow.addingTimeInterval(-7 * 86_400))
        #expect(parse("36h") == F.fixtureNow.addingTimeInterval(-36 * 3600))
        #expect(parse("30m") == F.fixtureNow.addingTimeInterval(-30 * 60))
        #expect(parse("2w") == F.fixtureNow.addingTimeInterval(-14 * 86_400))
        #expect(parse(" 1.5h ") == F.fixtureNow.addingTimeInterval(-5400))
    }

    @Test func calendarDates() {
        #expect(parse("2026-11-15") == F.date("2026-11-15T00:00:00Z"))
        #expect(parse("2026-11-15", .upper) == F.date("2026-11-16T00:00:00Z").addingTimeInterval(-0.001))
        #expect(parse("2026-02-30") == nil)
        #expect(parse("2026-13-01") == nil)
    }

    @Test func isoDateTimes() {
        #expect(parse("2026-11-30T09:15:00Z") == F.date("2026-11-30T09:15:00Z"))
        #expect(parse("2026-11-30T09:15:00.250Z") == F.date("2026-11-30T09:15:00Z").addingTimeInterval(0.25))
        #expect(parse("2026-11-30T09:15:00+02:00") == F.date("2026-11-30T07:15:00Z"))
        #expect(parse("2026-11-30T09:15:00") == F.date("2026-11-30T09:15:00Z")) // calendar time zone (UTC)
    }

    @Test func rejectsGarbage() {
        #expect(parse("") == nil)
        #expect(parse("next tuesday") == nil)
        #expect(parse("7x") == nil)
        #expect(parse("-3d") == nil)
        #expect(parse("d") == nil)
    }
}

@Suite struct PhraseSearchTests {
    @Test func quotesRequireAdjacentStemmedTokensIncludingStopwords() {
        let passages = ["launching the rocket, today", "launch rocket", "the rocket will launch", "launch the rockit today"]
        let index = TranscriptSearchIndex(documents: passages.map { SearchFixtures.doc($0) })
        #expect(index.search(SearchQuery(#""launch the rocket" missing"#)).map(\.document.text) == [passages[0]])
        #expect(index.search(SearchQuery(#""the rocket" "today""#)).count == 1)
        #expect(index.search(SearchQuery(#""the""#)).count == 3)
        #expect(index.search(SearchQuery(#""launch the rocket" "missing""#)).isEmpty)
    }

    @Test func fuzzySwitchKeepsStemming() {
        let index = TranscriptSearchIndex(documents: [SearchFixtures.doc("rockets"), SearchFixtures.doc("rockit")])
        var query = SearchQuery("rocket")
        #expect(index.search(query).count == 2)
        query.fuzzy = false
        #expect(index.search(query).map(\.document.text) == ["rockets"])
    }
}

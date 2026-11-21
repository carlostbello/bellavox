import Foundation
import LVCore
import LVParakeet
import Testing

@Suite struct ParakeetVocabularyTests {
    // Tiny vocabulary: 6 text tokens, blank 6. Key "6" is a surplus entry and must be ignored.
    static let json = #"{"0":"<unk>","1":"▁hel","2":"lo","3":"▁world","4":".","5":"▁a","6":"▁surplus","x":"junk"}"#

    func vocabulary() throws -> ParakeetVocabulary {
        try ParakeetVocabulary(jsonData: Data(Self.json.utf8), textTokenCount: 6, blankId: 6)
    }

    func token(_ id: Int, _ piece: String, _ start: Double, _ end: Double, _ p: Float = 0.8) -> TimedToken {
        TimedToken(id: id, piece: piece, start: start, end: end, probability: p)
    }

    @Test func parsesOnlyTextIds() throws {
        let vocab = try vocabulary()
        #expect(vocab.textTokenCount == 6)
        #expect(vocab.piece(1) == "▁hel")
        #expect(vocab.piece(6) == nil)
        #expect(vocab.piece(-1) == nil)
    }

    @Test func detokenizesBoundariesAndSkipsBlankAndUnknown() throws {
        let vocab = try vocabulary()
        #expect(vocab.detokenize([1, 2, 3, 4]) == "hello world.")
        #expect(vocab.detokenize([6, 1, 2, 0, 6]) == "hello")
        #expect(vocab.detokenize([]) == "")
        #expect(vocab.detokenize([5, 5]) == "a a")
    }

    @Test func missingTextIdIsAContractViolation() {
        let json = #"{"0":"<unk>","1":"▁a"}"#
        #expect(throws: ModelError.self) {
            try ParakeetVocabulary(jsonData: Data(json.utf8), textTokenCount: 3, blankId: 3)
        }
        #expect(throws: ModelError.self) {
            try ParakeetVocabulary(jsonData: Data("[1,2]".utf8), textTokenCount: 1, blankId: 1)
        }
    }

    @Test func groupsTokensIntoWordsKeepingTokenIndices() {
        let tokens = [
            token(1, "▁hel", 0.00, 0.08, 0.9),
            token(2, "lo", 0.08, 0.16, 0.7),
            token(3, "▁world", 0.40, 0.48),
            token(4, ".", 0.48, 0.56),
            token(5, "▁a", 0.80, 0.88),
        ]
        let words = ParakeetVocabulary.words(from: tokens)
        #expect(words.map(\.text) == ["hello", "world.", "a"])
        #expect(words.map(\.tokenRange) == [0..<2, 2..<4, 4..<5])
        #expect(words[0].start == 0 && words[0].end == 0.16)
        #expect(abs(words[0].confidence - 0.8) < 1e-6)
    }

    @Test func standalonePunctuationAttachesToThePreviousWord() {
        let tokens = [token(3, "▁world", 0.4, 0.48), token(9, "▁.", 0.48, 0.56), token(5, "▁a", 0.8, 0.88)]
        let words = ParakeetVocabulary.words(from: tokens)
        #expect(words.map(\.text) == ["world.", "a"])
        #expect(words[0].tokenRange == 0..<2)
    }

    @Test func unknownPiecesAddNoTextAndZeroConfidence() {
        let tokens = [token(1, "▁hel", 0, 0.08), token(0, "<unk>", 0.08, 0.16), token(5, "▁a", 0.3, 0.38)]
        let words = ParakeetVocabulary.words(from: tokens)
        #expect(words.map(\.text) == ["hel", "a"])
        #expect(words[0].confidence == 0)
        #expect(words[0].tokenRange == 0..<2)
        #expect(words[1].confidence > 0)
    }

    @Test func overlappingEstimatedEndsAreClippedWithoutReordering() {
        let tokens = [token(5, "▁a", 0.0, 0.32), token(5, "▁a", 0.08, 0.16)]
        let words = ParakeetVocabulary.words(from: tokens)
        #expect(words.count == 2)
        #expect(words[0].end == 0.08)
        #expect(words[0].start <= words[1].start)
    }
}

@Suite struct WindowPlannerTests {
    let planner = WindowPlanner()

    @Test func shortAudioIsOneWindow() {
        #expect(planner.plan(sampleCount: 0).isEmpty)
        #expect(planner.plan(sampleCount: 16_000) == [ASRWindow(index: 0, start: 0, end: 16_000, ownStart: 0, ownEnd: 16_000)])
        #expect(planner.plan(sampleCount: 230_400).count == 1)
    }

    @Test func justOverTheSingleWindowLimitSplits() {
        let windows = planner.plan(sampleCount: 230_401)
        #expect(windows == [
            ASRWindow(index: 0, start: 0, end: 204_800, ownStart: 0, ownEnd: 179_200),
            ASRWindow(index: 1, start: 153_600, end: 230_401, ownStart: 179_200, ownEnd: 230_401),
        ])
    }

    @Test(arguments: [1, 1_279, 1_280, 230_400, 230_401, 358_400, 358_410, 400_000, 1_120_000, 16_000 * 600 + 7])
    func planCoversTheAudioOnFrameBoundaries(count: Int) {
        let windows = planner.plan(sampleCount: count)
        #expect(!windows.isEmpty)
        #expect(windows.first?.ownStart == 0)
        #expect(windows.last?.ownEnd == count)
        #expect(windows.last?.end == count)
        for (i, w) in windows.enumerated() {
            #expect(w.index == i)
            #expect(w.start <= w.ownStart && w.ownStart < w.ownEnd && w.ownEnd <= w.end)
            #expect(w.start >= 0 && w.end <= count)
            #expect(w.sampleCount <= 230_400)
            #expect(w.ownStart - w.start <= 25_600 && w.end - w.ownEnd <= 25_600)
            for boundary in [w.start, w.ownStart, w.ownEnd, w.end] where boundary != count {
                #expect(boundary % 1_280 == 0)
            }
            if i > 0 { #expect(windows[i - 1].ownEnd == w.ownStart) }
        }
    }
}

@Suite struct SeamMergerTests {
    func word(_ text: String, _ start: Double, _ end: Double) -> DecodedWord {
        DecodedWord(text: text, start: start, end: end, confidence: 1, tokenRange: 0..<1)
    }

    /// Two windows meeting at 11.2 s.
    func merge(_ left: [DecodedWord], _ right: [DecodedWord]) -> [String] {
        SeamMerger().mergeWords([
            SeamWindow(ownStart: 0, ownEnd: 11.2, words: left),
            SeamWindow(ownStart: 11.2, ownEnd: 22.4, words: right),
        ]).map(\.text)
    }

    @Test func singleWindowKeepsEveryWord() {
        let words = [word("a", 0, 0.2), word("b", 20, 20.2)]
        let merged = SeamMerger().mergeWords([SeamWindow(ownStart: 0, ownEnd: 11.2, words: words)])
        #expect(merged.map(\.text) == ["a", "b"])
    }

    @Test func wordDuplicatedByMidpointJitterIsKeptOnce() {
        // Left sees "hello" with midpoint 11.18 (< b), right with midpoint 11.24 (>= b).
        let left = [word("say", 10.5, 10.9), word("hello", 11.0, 11.36)]
        let right = [word("hello", 11.08, 11.40), word("there", 11.5, 11.8)]
        #expect(merge(left, right) == ["say", "hello", "there"])
    }

    @Test func wordDroppedByMidpointJitterIsRecovered() {
        // Left midpoint 11.22 (not owned), right midpoint 11.17 (not owned): keep exactly one.
        let left = [word("say", 10.5, 10.9), word("hello", 11.04, 11.40)]
        let right = [word("hello", 11.0, 11.34), word("there", 11.5, 11.8)]
        #expect(merge(left, right) == ["say", "hello", "there"])
    }

    @Test func genuineRepeatAcrossTheSeamSurvives() {
        let left = [word("very", 11.00, 11.25), word("very", 11.30, 11.55)]
        let right = [word("very", 11.02, 11.26), word("very", 11.32, 11.56), word("good", 11.6, 11.9)]
        #expect(merge(left, right) == ["very", "very", "good"])
    }

    @Test func repeatedPhraseAwayFromTheSeamIsUntouched() {
        let left = [word("the", 2.0, 2.1), word("the", 2.2, 2.3), word("cat", 2.4, 2.7)]
        let right = [word("sat", 15.0, 15.3), word("sat", 15.4, 15.7)]
        #expect(merge(left, right) == ["the", "the", "cat", "sat", "sat"])
    }

    @Test func untimedEqualWordsBeyondToleranceAreNotMerged() {
        // Same text but 0.9 s apart: two different occurrences.
        let left = [word("no", 10.6, 10.8)]
        let right = [word("no", 11.5, 11.7)]
        #expect(merge(left, right) == ["no", "no"])
    }

    @Test func disagreeingWordsFollowTheMidpointRule() {
        let left = [word("cat", 11.0, 11.36)]
        let right = [word("hat", 11.05, 11.40)]
        #expect(merge(left, right) == ["cat", "hat"])
    }

    @Test func mergedOutputIsSortedByStart() {
        let left = [word("one", 10.0, 10.3), word("two", 10.9, 11.3)]
        let right = [word("two", 10.92, 11.32), word("three", 11.6, 11.9)]
        let merged = SeamMerger().mergeWords([
            SeamWindow(ownStart: 0, ownEnd: 11.2, words: left),
            SeamWindow(ownStart: 11.2, ownEnd: 22.4, words: right),
        ])
        #expect(merged.map(\.text) == ["one", "two", "three"])
        #expect(zip(merged, merged.dropFirst()).allSatisfy { $0.start <= $1.start && $0.end <= $1.start })
    }
}

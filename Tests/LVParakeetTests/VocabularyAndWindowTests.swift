import Foundation
import LVCore
@testable import LVParakeet
import LVTestSupport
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

    @Test func isolatedOpeningPunctuationAndStraightQuotesAttachToWords() {
        let pieces = ["▁say", "▁(", "▁hello", "▁)", "▁then", "▁\"", "▁good", "▁day", "▁\""]
        let tokens = pieces.enumerated().map { token($0.offset, $0.element, Double($0.offset), Double($0.offset + 1)) }
        let words = ParakeetVocabulary.words(from: tokens)
        #expect(words.map(\.text) == ["say", "(hello)", "then", "\"good", "day\""])
        #expect(words.map(\.tokenRange) == [0..<1, 1..<4, 4..<5, 5..<7, 7..<9])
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
        #expect(planner.plan([]).isEmpty)
        #expect(planner.plan(Array(repeating: 0, count: 16_000)) ==
                [ASRWindow(index: 0, start: 0, end: 16_000, ownStart: 0, ownEnd: 16_000)])
        #expect(planner.plan(Array(repeating: 0, count: 240_000)).count == 1)
        #expect(planner.plan(Array(repeating: 0, count: 255_000), allowLongForm: false).first?.end == 240_000)
    }

    @Test func prefersTheLastWholePauseAndKeepsBothHalves() {
        let lead = Signals.sine(frequency: 220, seconds: 10)
        let earlyPause = Signals.silence(seconds: 0.6)
        let middle = Signals.sine(frequency: 220, seconds: 2)
        let pause = Signals.silence(seconds: 0.8)
        let tail = Signals.sine(frequency: 220, seconds: 4)
        let samples = lead + earlyPause + middle + pause + tail
        let midpoint = 13 * 16_000
        #expect(planner.plan(samples) == [
            ASRWindow(index: 0, start: 0, end: midpoint, ownStart: 0, ownEnd: midpoint),
            ASRWindow(index: 1, start: midpoint, end: samples.count, ownStart: midpoint, ownEnd: samples.count),
        ])
    }

    @Test func pauseMayStraddleTheCapWhenItsMidpointFits() {
        let speech = Signals.sine(frequency: 220, seconds: 14.4)
        let pause = Signals.silence(seconds: 1)
        let tail = Signals.sine(frequency: 220, seconds: 2)
        let windows = planner.plan(speech + pause + tail)
        #expect(windows.first?.end == 238_400)
        #expect(windows.last?.start == windows.first?.end)
    }

    @Test func steadyRoomNoiseAndSoftOpeningRemainInTheFirstPiece() {
        let preRoll = Signals.silence(seconds: 0.4)
        let room = Signals.sine(frequency: 73, seconds: 1, amplitude: 0.001)
        let opening = Signals.sine(frequency: 220, seconds: 1, amplitude: 0.002)
        let body = Signals.sine(frequency: 220, seconds: 10)
        let pause = Signals.silence(seconds: 0.8)
        let tail = Signals.sine(frequency: 220, seconds: 4)
        let windows = planner.plan(preRoll + room + opening + body + pause + tail)
        #expect(windows.first?.start == 0)
        #expect(windows.first?.end == 204_800)
        #expect(windows.last?.start == 204_800)
    }

    @Test(arguments: [240_001, 400_000, 1_120_000])
    func hardCutsCoverContinuousSpeechWithinTheCoreMLLimit(count: Int) {
        let samples = (0..<count).map { Float(0.1 * sin(Double($0) * 0.1)) }
        let windows = planner.plan(samples)
        #expect(windows.first?.ownStart == 0)
        #expect(windows.last?.ownEnd == count)
        #expect(windows.last?.end == count)
        for (index, window) in windows.enumerated() {
            #expect(window.index == index)
            #expect(window.start <= window.ownStart && window.ownStart < window.ownEnd && window.ownEnd <= window.end)
            #expect(window.sampleCount <= 240_000)
            if index > 0 {
                let previous = windows[index - 1]
                #expect(previous.ownEnd == window.ownStart)
                #expect(previous.end - window.start == 10_240)
            }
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

    @Test(arguments: [
        (["Check", "their"], ["Files", "over", "there"], "Check their files over there"),
        (["Ask", "someone"], ["Else", "about", "it"], "Ask someone else about it"),
        (["Ask"], ["Some", "one", "else", "about", "it"], "Ask some one else about it"),
        (["We", "finish", "today."], ["Then", "we", "can", "go"], "We finish today. Then we can go"),
        (["We", "should", "do."], ["Onboarding", "audits"], "We should do onboarding audits"),
        (["This", "is", "very"], ["Very", "good"], "This is very very good"),
    ])
    func pauseSeamsKeepDisagreeingAndRepeatedWordsWithoutMatching(example: ([String], [String], String)) {
        let left = example.0.enumerated().map { word($0.element, 9 + Double($0.offset) * 0.2, 10) }
        let right = example.1.enumerated().map { word($0.element, 10 + Double($0.offset) * 0.2, 11) }
        let windows = [
            SeamWindow(ownStart: 0, ownEnd: 10, words: left, overlapsPrevious: false),
            SeamWindow(ownStart: 10, ownEnd: 20, words: right, overlapsPrevious: false),
        ]
        #expect(ParakeetEngine.joinWords(windows).map(\.text).joined(separator: " ") == example.2)
    }

    @Test func joinKeepsProperNounsActiveTermsAndCapitalizedPronouns() {
        let left = SeamWindow(ownStart: 0, ownEnd: 10, words: [word("Discuss", 2, 3)], overlapsPrevious: false)
        for first in ["Friday", "GitHub", "Onboarding", "I’m"] {
            let right = SeamWindow(ownStart: 10, ownEnd: 20, words: [word(first, 11, 12)], overlapsPrevious: false)
            #expect(ParakeetEngine.joinWords([left, right], terms: ["Onboarding"]).map(\.text) == ["Discuss", first])
        }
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

import Foundation
import LVCore
import Testing
@testable import LVMeetings

@Suite struct RollingSeamMergerTests {
    private func w(_ text: String, _ start: Double, _ end: Double) -> TimedWord {
        TimedWord(text: text, start: start, end: end, confidence: 0.9)
    }

    @Test func overlapWordDecodedByBothWindowsIsKeptOnce() {
        // Boundary 5.0. "budget" straddles it and both windows decode it with 80 ms jitter.
        let left = RollingSeamWindow(ownStart: -.infinity, ownEnd: 5.0, words: [
            w("We", 3.8, 4.0), w("need", 4.1, 4.4), w("budget", 4.6, 5.3),
        ])
        let right = RollingSeamWindow(ownStart: 5.0, ownEnd: .infinity, words: [
            w("need", 4.18, 4.46), w("Budget,", 4.68, 5.34), w("approval.", 5.5, 6.1),
        ])
        let merged = RollingSeamMerger().merge([left, right])
        // The pair's mean midpoint (4.98 s) is before the boundary: the left copy is kept once.
        #expect(merged.map(\.text) == ["We", "need", "budget", "approval."])
    }

    @Test func wordDroppedByMidpointJitterIsRecovered() {
        // Left midpoint 5.01 (owned by right), right midpoint 4.99 (owned by left): without the
        // seam match neither window would keep it.
        let left = RollingSeamWindow(ownStart: -.infinity, ownEnd: 5.0, words: [w("alpha", 4.0, 4.4), w("beta", 4.82, 5.2)])
        let right = RollingSeamWindow(ownStart: 5.0, ownEnd: .infinity, words: [w("beta", 4.78, 5.2), w("gamma", 5.6, 6.0)])
        #expect(RollingSeamMerger().merge([left, right]).map(\.text) == ["alpha", "beta", "gamma"])
    }

    @Test func genuineRepeatsSurvive() {
        let left = RollingSeamWindow(ownStart: -.infinity, ownEnd: 5.0, words: [
            w("very", 4.2, 4.5), w("very", 4.6, 4.9), w("good", 5.0, 5.3),
        ])
        let right = RollingSeamWindow(ownStart: 5.0, ownEnd: .infinity, words: [
            w("very", 4.22, 4.52), w("very", 4.62, 4.92), w("good", 5.02, 5.32), w("indeed.", 5.4, 5.9),
        ])
        let merged = RollingSeamMerger().merge([left, right])
        #expect(merged.map(\.text) == ["very", "very", "good", "indeed."])
    }

    @Test func mergedTimestampsAreMonotonic() {
        let left = RollingSeamWindow(ownStart: -.infinity, ownEnd: 2.0, words: [w("one", 0.0, 1.0), w("two", 0.9, 1.95)])
        let right = RollingSeamWindow(ownStart: 2.0, ownEnd: .infinity, words: [w("three", 2.0, 2.6), w("four", 2.5, 3.0)])
        let merged = RollingSeamMerger().merge([left, right])
        #expect(merged.map(\.text) == ["one", "two", "three", "four"])
        for (a, b) in zip(merged, merged.dropFirst()) {
            #expect(a.start <= b.start)
            #expect(a.end <= b.start)
            #expect(a.start <= a.end)
        }
    }

    @Test func emptyAndNonFiniteWordsAreDropped() {
        let window = RollingSeamWindow(ownStart: -.infinity, ownEnd: .infinity, words: [
            w(" ", 0, 0.2), w("ok", 0.3, 0.5), w("bad", .nan, 1), w("fine", 1.0, 0.9),
        ])
        let merged = RollingSeamMerger().merge([window])
        #expect(merged.map(\.text) == ["ok", "fine"])
        #expect(merged[1].end == 1.0)
    }

    @Test func settledSplitEmitsOnlyClosedSentencesBeforeWatermark() {
        let words = [
            w("Hello", 0.0, 0.4), w("there.", 0.5, 0.9),            // closed by punctuation
            w("Next", 1.0, 1.3), w("point", 1.4, 1.8),               // closed by a 1.2 s pause
            w("And", 3.0, 3.2), w("then", 3.3, 3.6), w("we", 3.7, 3.9),  // still open
        ]
        let split = RollingSeamMerger.splitSettled(words: words, settledWatermark: 4.0, minPauseSeconds: 0.6)
        #expect(split.settled.map { $0.map(\.text).joined(separator: " ") } == ["Hello there.", "Next point"])
        #expect(split.tail.map(\.text) == ["And", "then", "we"])
    }

    @Test func closedSentenceEndingPastWatermarkStaysInTail() {
        let words = [w("Hello", 0.0, 0.4), w("there.", 0.5, 0.9), w("Second", 1.0, 1.5), w("one.", 1.6, 2.4)]
        let split = RollingSeamMerger.splitSettled(words: words, settledWatermark: 2.0)
        #expect(split.settled.count == 1)
        #expect(split.tail.map(\.text) == ["Second", "one."])
    }

    @Test func trailingWordClosesByPauseOnlyWhenWatermarkIsFarEnoughPastIt() {
        let words = [w("Okay", 0.0, 0.4), w("so", 0.5, 0.8)]
        #expect(RollingSeamMerger.splitSettled(words: words, settledWatermark: 1.2).settled.isEmpty)
        let later = RollingSeamMerger.splitSettled(words: words, settledWatermark: 1.5)
        #expect(later.settled.map { $0.map(\.text) } == [["Okay", "so"]])
        #expect(later.tail.isEmpty)
    }

    @Test func overlongSentenceIsForcedClosed() {
        let words = (0..<20).map { w("word\($0)", Double($0) * 0.5, Double($0) * 0.5 + 0.4) }
        let split = RollingSeamMerger.splitSettled(words: words, settledWatermark: 20, minPauseSeconds: 0.6, maxSegmentSeconds: 4)
        #expect(split.settled.count >= 2)
        for sentence in split.settled {
            #expect((sentence.last?.end ?? 0) - (sentence.first?.start ?? 0) <= 4)
        }
        #expect(split.settled.flatMap { $0 }.count + split.tail.count == 20)
    }

    @Test func closingQuotesStillEndASentence() {
        let words = [w("He", 0, 0.2), w("said", 0.3, 0.5), w("\"stop.\"", 0.6, 0.9), w("Then", 1.0, 1.2)]
        let split = RollingSeamMerger.splitSettled(words: words, settledWatermark: 3)
        #expect(split.settled.first?.map(\.text) == ["He", "said", "\"stop.\""])
    }
}

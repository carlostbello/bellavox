import Foundation
import LVCore
import Testing
@testable import LVDiarization

/// Builds `[frame][2]` probabilities from two columns.
private func frames(_ a: [Float], _ b: [Float]? = nil) -> [[Float]] {
    let other = b ?? [Float](repeating: 0, count: a.count)
    return zip(a, other).map { [$0, $1] }
}

private func approx(_ x: Double, _ y: Double, _ tol: Double = 1e-9) -> Bool { abs(x - y) < tol }

@Suite("TurnBuilder")
struct TurnBuilderTests {
    let options = DiarizationOptions()  // 0.60 / 0.40, gap 0.16 s, min turn 0.16 s
    let period = 0.08

    @Test func hysteresisUsesOnsetAndOffset() {
        // 0.55 never triggers; once on, values >= 0.40 keep it on; 0.30 ends it.
        let p: [Float] = [0.1, 0.55, 0.1, 0.7, 0.5, 0.45, 0.3, 0.1, 0.1]
        let turns = TurnBuilder.build(probabilities: frames(p), framePeriod: period, options: options)
        #expect(turns.count == 1)
        #expect(turns[0].speaker == 0)
        #expect(approx(turns[0].start, 0.24))
        #expect(approx(turns[0].end, 0.48))
        #expect(abs(turns[0].meanProbability - Float((0.7 + 0.5 + 0.45) / 3)) < 1e-6)
    }

    @Test func bridgesShortGapsOnly() {
        // Active 0-4, gap of 2 frames (0.16 s) -> bridged; then gap of 3 frames (0.24 s) -> kept apart.
        let p: [Float] = [0.9, 0.9, 0.9, 0.9, 0.9, 0.1, 0.1, 0.9, 0.9, 0.9, 0.1, 0.1, 0.1, 0.9, 0.9, 0.9]
        let turns = TurnBuilder.build(probabilities: frames(p), framePeriod: period, options: options)
        #expect(turns.count == 2)
        #expect(approx(turns[0].start, 0))
        #expect(approx(turns[0].end, 0.80))
        #expect(approx(turns[1].start, 1.04))
        #expect(approx(turns[1].end, 1.28))
    }

    @Test func dropsIslandsShorterThanMinimum() {
        // One active frame (0.08 s) is dropped; two frames (0.16 s) are kept.
        let p: [Float] = [0.1, 0.9, 0.1, 0.1, 0.1, 0.1, 0.9, 0.9, 0.1]
        let turns = TurnBuilder.build(probabilities: frames(p), framePeriod: period, options: options)
        #expect(turns.count == 1)
        #expect(approx(turns[0].start, 0.48))
        #expect(approx(turns[0].end, 0.64))
    }

    @Test func keepsOverlapAndClosesAtEnd() {
        let a: [Float] = [0.9, 0.9, 0.9, 0.9, 0.9, 0.9]
        let b: [Float] = [0.1, 0.1, 0.8, 0.8, 0.8, 0.8]
        let turns = TurnBuilder.build(probabilities: frames(a, b), framePeriod: period, options: options)
        #expect(turns.count == 2)
        #expect(turns[0].speaker == 0 && approx(turns[0].start, 0) && approx(turns[0].end, 0.48))
        #expect(turns[1].speaker == 1 && approx(turns[1].start, 0.16) && approx(turns[1].end, 0.48))
    }

    @Test func emptyInputs() {
        #expect(TurnBuilder.build(probabilities: [], framePeriod: period, options: options).isEmpty)
        #expect(TurnBuilder.build(probabilities: frames([0.1, 0.2]), framePeriod: period, options: options).isEmpty)
    }

    @Test func resultSaturationCountsSlotsWithTurns() {
        let p: [[Float]] = (0..<10).map { _ in [0.9, 0.9, 0.9, 0.9] }
        let full = SortformerPipeline.makeResult(probabilities: p, framePeriod: period, options: options, maxSpeakers: 4)
        #expect(full.speakerCount == 4)
        #expect(full.saturated)
        let partial = SortformerPipeline.makeResult(probabilities: p.map { [$0[0], 0, 0, 0] }, framePeriod: period,
                                                    options: options, maxSpeakers: 4)
        #expect(partial.speakerCount == 1)
        #expect(!partial.saturated)
    }
}

@Suite("SpeakerAligner")
struct SpeakerAlignerTests {
    let period = 0.08
    let source = CaptureSourceID.systemAudio

    private func result(_ probabilities: [[Float]]) -> DiarizationResult {
        SortformerPipeline.makeResult(probabilities: probabilities, framePeriod: period, options: DiarizationOptions(),
                                      maxSpeakers: 4)
    }

    private func word(_ start: Double, _ end: Double) -> TimedWord {
        TimedWord(text: "w", start: start, end: end, confidence: 0.9)
    }

    @Test func singleSpeaker() {
        let d = result((0..<100).map { _ in [0.9, 0.02, 0.01, 0.0] })
        let out = SpeakerAligner.attribute(words: [word(1.0, 1.5), word(3.0, 3.2)], diarization: d, source: source)
        #expect(out == [.speaker(SpeakerKey(source: source, slot: 1)), .speaker(SpeakerKey(source: source, slot: 1))])
    }

    @Test func turnHandoff() {
        // Slot 0 for 0-2 s, slot 1 for 2-4 s.
        let p: [[Float]] = (0..<50).map { f in f < 25 ? [0.9, 0.05, 0, 0] : [0.05, 0.9, 0, 0] }
        let d = result(p)
        let out = SpeakerAligner.attribute(words: [word(0.5, 1.0), word(2.5, 3.0), word(1.8, 2.2)], diarization: d, source: source)
        #expect(out[0] == .speaker(SpeakerKey(source: source, slot: 1)))
        #expect(out[1] == .speaker(SpeakerKey(source: source, slot: 2)))
        // Both speakers cover the word, but at different times: don't call it simultaneous
        // speech or confidently name one of them.
        #expect(out[2] == .unknown(source))
    }

    @Test func simultaneousSpeechIsOverlap() {
        let d = result((0..<50).map { _ in [0.85, 0.8, 0, 0] })
        let out = SpeakerAligner.attribute(words: [word(1.0, 1.4)], diarization: d, source: source)
        #expect(out == [.overlap([SpeakerKey(source: source, slot: 1), SpeakerKey(source: source, slot: 2)])])
    }

    @Test func weakOrAmbiguousEvidenceIsUnknown() {
        // Below onset: no turns at all.
        let quiet = result((0..<50).map { _ in [0.3, 0.2, 0, 0] })
        #expect(SpeakerAligner.attribute(words: [word(1.0, 1.4)], diarization: quiet, source: source) == [.unknown(source)])
        // Slot 0 has a turn (0.62); slot 1 only has dropped one-frame islands but its mean over the word
        // (frames 12-15: 0.95, 0.35, 0.35, 0.35 -> 0.5) leaves a margin of 0.12 < 0.15.
        let close = result((0..<50).map { f -> [Float] in [0.62, f % 4 == 0 ? 0.95 : 0.35, 0, 0] })
        #expect(close.turns.map(\.speaker) == [0])
        #expect(SpeakerAligner.attribute(words: [word(0.96, 1.28)], diarization: close, source: source) == [.unknown(source)])
        // Word beyond the diarized extent.
        let short = result((0..<10).map { _ in [0.9, 0, 0, 0] })
        #expect(SpeakerAligner.attribute(words: [word(5.0, 5.5)], diarization: short, source: source) == [.unknown(source)])
    }

    @Test func emptyDiarization() {
        let empty = DiarizationResult(turns: [], frameProbabilities: [], framePeriod: period, speakerCount: 0, saturated: false)
        let words = [word(0, 0.3), word(0.4, 0.4), word(1, 2)]
        let out = SpeakerAligner.attribute(words: words, diarization: empty, source: .microphone)
        #expect(out == [Attribution](repeating: .unknown(.microphone), count: 3))
        #expect(SpeakerAligner.attribute(words: [], diarization: empty, source: .microphone).isEmpty)
    }

    @Test func zeroLengthWordSamplesItsFrame() {
        let d = result((0..<50).map { _ in [0.9, 0, 0, 0] })
        #expect(SpeakerAligner.attribute(words: [word(1.0, 1.0)], diarization: d, source: source)
            == [.speaker(SpeakerKey(source: source, slot: 1))])
    }

    @Test func scoresIntegrateOverWordInterval() {
        // Frame 0 = 1.0, frame 1 = 0.0 for slot 0; word covers the second half of frame 0 and first half of frame 1.
        let d = DiarizationResult(turns: [], frameProbabilities: [[1, 0], [0, 0]], framePeriod: 0.1, speakerCount: 0, saturated: false)
        let s = SpeakerAligner.scores(start: 0.05, end: 0.15, diarization: d)
        #expect(s.count == 2)
        #expect(abs(s[0].meanProbability - 0.5) < 1e-9)
        #expect(s[0].coverage == 0)
    }

    @Test func renumberByFirstAppearance() {
        // Slot 2 speaks first, then slot 0.
        let p: [[Float]] = (0..<20).map { f in f < 10 ? [0, 0, 0.9, 0] : [0.9, 0, 0, 0] }
        let renumbered = SpeakerAligner.renumberByFirstAppearance(result(p))
        #expect(renumbered.turns.map(\.speaker) == [0, 1])
        #expect(renumbered.frameProbabilities[0] == [0.9, 0, 0, 0])
        #expect(renumbered.frameProbabilities[15] == [0, 0.9, 0, 0])
    }

    /// Brute-force reference: scans every turn for the word (the pre-index algorithm).
    private func referenceCoverage(_ w: TimedWord, _ d: DiarizationResult, slots: Int) -> [Double] {
        let end = w.end > w.start ? w.end : w.start + SpeakerAligner.minimumWordDuration
        var covered = [Double](repeating: 0, count: slots)
        for t in d.turns where t.speaker >= 0 && t.speaker < slots {
            covered[t.speaker] += SpeakerAligner.intersection(w.start, end, t.start, t.end)
        }
        return covered.map { min(1, $0 / (end - w.start)) }
    }

    @Test func alignsAOneHourMeetingQuicklyAndMatchesBruteForce() {
        // 1 hour, ~1,000 turns (3.6 s each, rotating over 4 slots with some overlap), ~10,000 words.
        let hour = 3600.0
        let turnCount = 1000
        let turnLength = hour / Double(turnCount)
        var turns: [SpeakerTurn] = []
        for i in 0..<turnCount {
            let start = Double(i) * turnLength
            // Every 7th turn overlaps the next speaker by 0.5 s; shuffled order exercises sorting.
            let end = start + turnLength + (i % 7 == 0 ? 0.5 : 0)
            turns.append(SpeakerTurn(speaker: i % 4, start: start, end: min(hour, end), meanProbability: 0.9))
        }
        turns.reverse()
        let frameCount = Int(hour / period)
        let probabilities: [[Float]] = (0..<frameCount).map { f in
            let slot = min(turnCount - 1, Int(Double(f) * period / turnLength)) % 4
            var row: [Float] = [0.02, 0.02, 0.02, 0.02]
            row[slot] = 0.9
            return row
        }
        let d = DiarizationResult(turns: turns, frameProbabilities: probabilities, framePeriod: period,
                                  speakerCount: 4, saturated: true)
        let words = (0..<10_000).map { i -> TimedWord in
            let start = Double(i) * 0.36
            return word(start, start + 0.3)
        }

        let clock = ContinuousClock()
        var out: [Attribution] = []
        let elapsed = clock.measure {
            out = SpeakerAligner.attribute(words: words, diarization: d, source: source)
        }
        #expect(out.count == words.count)
        // The old per-word scan of all turns was O(words x turns); the index keeps this well under a second.
        #expect(elapsed < .seconds(2), "alignment took \(elapsed)")

        // Spot-check coverage against the brute-force scan.
        let index = SpeakerAligner.Index(d)
        for i in stride(from: 0, to: words.count, by: 97) {
            let fast = index.scores(start: words[i].start, end: words[i].end).map(\.coverage)
            let reference = referenceCoverage(words[i], d, slots: 4)
            #expect(zip(fast, reference).allSatisfy { abs($0 - $1) < 1e-9 }, "word \(i)")
        }
        // A word fully inside a single-speaker turn is attributed to that speaker.
        #expect(out[5] == .speaker(SpeakerKey(source: source, slot: 1)))
    }
}

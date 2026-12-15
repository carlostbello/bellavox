import Testing
import LVCore
import LVDSP
@testable import LVMeetings

struct AlignedEchoTests {
    private func segment(_ source: CaptureSourceID, _ text: String, _ start: Double, _ end: Double) -> TranscriptSegment {
        SegmentBuilder.build(words: RollingFixtures.sentence(text, start, end), attributions: [], source: source)[0]
    }

    private func evidence(interruption: Range<Int> = 0..<0) -> EchoBleedAnalysis {
        let reference = (0..<1200).map { -Float(18 + ($0 * 37 % 23)) }
        var mic = reference.map { $0 - 2 }
        for i in interruption { mic[i] = -3 }
        var parameters = EchoBleedClassifier.Parameters()
        parameters.reconcileTranscriptEcho = true
        return EchoBleedAnalysis(microphone: .init(decibels: mic), system: .init(decibels: reference), parameters: parameters)
    }

    @Test func simultaneousPrefixNeedsAlignedWordsAndStablePlayback() {
        let reference = segment(.systemAudio, "We should visit the park tomorrow.", 4, 7)
        let prefix = segment(.microphone, "We should visit the park.", 4, 6.5)
        let delayed = segment(.microphone, "We should visit the park.", 5, 7.5)
        let analysis = evidence()
        #expect(SegmentBuilder.suppressingBleed([reference, prefix], analysis: analysis).suppressed == [prefix])
        #expect(SegmentBuilder.suppressingBleed([reference, delayed], analysis: analysis).suppressed.isEmpty)
        #expect(SegmentBuilder.suppressingBleed([prefix], analysis: analysis).suppressed.isEmpty)
        let interrupted = evidence(interruption: 230..<242)
        #expect(SegmentBuilder.suppressingBleed([reference, prefix], analysis: interrupted).suppressed.isEmpty)
    }

    @Test func crossBoundaryCarryoverNeedsPlaybackAndContiguousReference() {
        // The first mic word is three seconds into the system sentence. Omit one system
        // word, continue into another line and split the final two short answers.
        let system = [
            segment(.systemAudio, "One two three four five six open the garden gate.", 1, 6),
            segment(.systemAudio, "And then walk outside.", 6, 8),
            segment(.systemAudio, "Of course.", 8, 9),
            segment(.systemAudio, "Agreed.", 9, 9.5)
        ]
        let mic = [
            segment(.microphone, "Open the garden gate and walk outside.", 4, 8),
            segment(.microphone, "Of course.", 8, 9),
            segment(.microphone, "Agreed.", 9, 9.5)
        ]
        let all = system + mic
        let result = SegmentBuilder.suppressingBleed(all, analysis: evidence())
        #expect(result.suppressed.map(\.id) == mic.map(\.id))
        #expect(result.kept.map(\.id) == system.map(\.id))
        let interrupted = SegmentBuilder.suppressingBleed(all, analysis: evidence(interruption: 450..<470))
        #expect(interrupted.kept.contains(mic[2]))
        let incomplete = SegmentBuilder.suppressingBleed(all, analysis: evidence(), covered: 7.5)
        #expect(incomplete.suppressed.isEmpty)
        let isolated = SegmentBuilder.suppressingBleed(system + Array(mic.suffix(2)), analysis: evidence())
        #expect(isolated.suppressed.isEmpty)
        for text in ["Open the garden gate and stay outside.", "Open the garden gate and walk outside now."] {
            let different = segment(.microphone, text, 4, 8)
            #expect(SegmentBuilder.suppressingBleed(system + [different], analysis: evidence()).suppressed.isEmpty)
        }
    }
}

import Foundation
import Testing
import LVDSP

@Suite struct PauseSegmenterTests {
    @Test func dictationCutsAtTheMidpointAfterItsMinimumPieceLength() {
        var segmenter = PauseSegmenter.forDictation()
        let opening = (0..<16_000).map { Float(sin(Double($0) * 0.1)) / 4 }
        #expect(segmenter.push(Array(repeating: 0, count: 1_600)) == nil)
        for _ in 0..<12 { #expect(segmenter.push(opening) == nil) }
        #expect(segmenter.push(Array(repeating: 0, count: 640 * 16)) == nil)
        #expect(segmenter.push(Array(repeating: 0, count: 20 * 16)) == 198_880)
    }

    @Test func meetingUsesTheLongPiecePauseThresholdAndHandlesSplitFrames() {
        var segmenter = PauseSegmenter.forMeeting()
        let audio = (0..<(8 * 16_000)).map { Float(sin(Double($0) * 0.1)) / 4 }
        #expect(segmenter.push(Array(repeating: 0, count: 1_600)) == nil)
        #expect(segmenter.push(audio.prefix(12_345)) == nil)
        #expect(segmenter.push(audio.dropFirst(12_345)) == nil)
        #expect(segmenter.push(Array(repeating: 0, count: 460 * 16)) == nil)
        #expect(segmenter.push(Array(repeating: 0, count: 20 * 16)) == 133_440)
    }
}

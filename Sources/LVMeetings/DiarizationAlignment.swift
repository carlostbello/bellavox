import Foundation
import LVCore
import LVDiarization

/// Maps timed words of one track to speaker attributions (one per word, same order).
public typealias WordAttributor = @Sendable (_ words: [TimedWord], _ diarization: DiarizationResult, _ source: CaptureSourceID) -> [Attribution]

/// Aligns the remote track's words with Sortformer. The microphone represents the local speaker.
public enum DiarizationAlignment {
    static let microphone = Attribution.speaker(SpeakerKey(source: .microphone, slot: 0))

    public static let sortformer: WordAttributor = { words, diarization, source in
        if source == .microphone { return Array(repeating: microphone, count: words.count) }
        return SpeakerAligner.attribute(words: words, diarization: diarization, source: source)
    }
}

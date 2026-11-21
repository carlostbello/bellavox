import Foundation
import LVCore
import LVDiarization

/// Maps timed words of one track to speaker attributions (one per word, same order).
public typealias WordAttributor = @Sendable (_ words: [TimedWord], _ diarization: DiarizationResult, _ source: CaptureSourceID) -> [Attribution]

/// The only coupling point between LVMeetings and agent B2's aligner.
///
/// Assumed signature (implementation-plan §3.1):
/// `SpeakerAligner.attribute(words: [TimedWord], diarization: DiarizationResult, source: CaptureSourceID) -> [Attribution]`
/// (static, one attribution per word). If B2's return type differs, adapt it here only.
public enum DiarizationAlignment {
    public static let sortformer: WordAttributor = { words, diarization, source in
        SpeakerAligner.attribute(words: words, diarization: diarization, source: source)
    }
}

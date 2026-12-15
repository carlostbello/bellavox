import LVCore
import LVDSP
import LVText

/// A spoken stop requires the same timed suffix in two advancing snapshots.
struct SpokenStop {
    struct Match {
        let start: HostTime
        let end: HostTime
    }

    private var previous: Match?

    mutating func observe(_ result: ASRResult, in audio: AudioSpan, phrase: String) -> Match? {
        let match = Self.candidate(result, in: audio, phrase: phrase)
        defer { previous = match }
        guard let match, let previous, abs(match.start.seconds(since: previous.start)) <= 0.24,
              abs(match.end.seconds(since: previous.end)) <= 0.24 else { return nil }
        return match
    }

    private static func candidate(_ result: ASRResult, in audio: AudioSpan, phrase: String) -> Match? {
        let count = phrase.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).count
        guard count >= 2, result.words.count >= count, !result.rejectedAsSilence,
              OutputTransforms.trimStopPhrase(result.text, phrase: phrase) != result.text else { return nil }
        let suffix = result.words.suffix(count)
        let words = suffix.map(\.text).joined(separator: " ")
        guard OutputTransforms.trimStopPhrase(words, phrase: phrase).isEmpty,
              suffix.allSatisfy({ $0.confidence >= 0.55 && $0.start >= 0 && $0.end >= $0.start && $0.end <= audio.duration }),
              let first = suffix.first, let last = suffix.last,
              (0...3).contains(last.end - first.start),
              (0.5...2.5).contains(audio.duration - last.end) else { return nil }
        let end = audio.start.adding(seconds: last.end)
        guard isQuiet(after: end, in: audio) else { return nil }
        return Match(start: audio.start.adding(seconds: first.start), end: end)
    }

    static func isQuiet(after end: HostTime, in audio: AudioSpan) -> Bool {
        guard audio.start <= end else { return false }
        let available = audio.contiguousEnd.seconds(since: end)
        guard (0.5...2.5).contains(available) else { return false }
        // Emission times are approximate. Allow 160 ms for word decay, then reject
        // any audible continuation through the newest captured sample.
        let offset = end.seconds(since: audio.start) + 0.16
        let start = Int((offset * CanonicalAudio.sampleRate).rounded(.up))
        return QuietPieceAudio.heardNothing(audio.samples[start...])
    }
}

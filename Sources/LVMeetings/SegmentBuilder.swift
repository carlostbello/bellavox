import Foundation
import LVCore
import LVDSP

/// A closed time range in seconds from the meeting origin.
public struct TimeRange: Sendable, Equatable, Hashable {
    public let start: Double
    public let end: Double
    public init(start: Double, end: Double) {
        self.start = start
        self.end = max(start, end)
    }
}

/// Builds transcript segments from attributed words of one track. Pure.
///
/// A new segment starts when the pause between words exceeds
/// `maxPauseSeconds`, when a capture gap lies between two words, after a sentence end, or when a
/// segment would exceed `maxSegmentSeconds`. One speaker is chosen per segment by word duration.
///
/// Segment ids are stable: `"\(source.rawValue)-\(Int(start * 1000))"`, so reprocessing with the
/// same output re-anchors user edits. A colliding id (two segments starting in the same
/// millisecond) gets a `~N` suffix.
public enum SegmentBuilder {
    public struct Options: Sendable, Equatable {
        public var maxPauseSeconds: Double
        public var maxSegmentSeconds: Double
        public init(maxPauseSeconds: Double = 1.5, maxSegmentSeconds: Double = 30) {
            self.maxPauseSeconds = maxPauseSeconds
            self.maxSegmentSeconds = maxSegmentSeconds
        }
    }

    public static func segmentID(source: CaptureSourceID, start: Double) -> String {
        let ms = start.isFinite ? Int((start * 1000).rounded(.down)) : 0
        return "\(source.rawValue)-\(ms)"
    }

    public static func build(words input: [TimedWord], attributions: [Attribution], source: CaptureSourceID, gaps: [TimeRange] = [], options: Options = Options()) -> [TranscriptSegment] {
        // Keep attribution aligned with words while dropping unusable words.
        var words: [TimedWord] = []
        var attrs: [Attribution] = []
        for (index, word) in input.enumerated() {
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, word.start.isFinite, word.end.isFinite else { continue }
            var cleaned = word
            cleaned.text = text
            cleaned.end = max(word.start, word.end)
            words.append(cleaned)
            attrs.append(index < attributions.count ? attributions[index] : .unknown(source))
        }

        var segments: [TranscriptSegment] = []
        var usedIDs = Set<String>()
        var current: [TimedWord] = []
        var speakerDurations: [SpeakerKey: Double] = [:]
        var speakerOrder: [SpeakerKey] = []

        func flush() {
            guard let first = current.first, let last = current.last else { return }
            let attribution: Attribution
            if source == .microphone {
                attribution = DiarizationAlignment.microphone
            } else if let speaker = speakerOrder.max(by: { speakerDurations[$0, default: 0] < speakerDurations[$1, default: 0] }) {
                attribution = .speaker(speaker)
            } else {
                attribution = .unknown(source)
            }
            var id = segmentID(source: source, start: first.start)
            if usedIDs.contains(id) {
                var k = 1
                while usedIDs.contains("\(id)~\(k)") { k += 1 }
                id = "\(id)~\(k)"
            }
            usedIDs.insert(id)
            let text = current.map(\.text).joined(separator: " ")
            segments.append(TranscriptSegment(id: id, source: source, attribution: attribution, start: first.start, end: max(first.start, last.end), text: text, words: current))
            current.removeAll()
            speakerDurations.removeAll(keepingCapacity: true)
            speakerOrder.removeAll(keepingCapacity: true)
        }

        for (index, word) in words.enumerated() {
            if let last = current.last, let first = current.first {
                let pause = word.start - last.end
                let crossesGap = gaps.contains { $0.start < word.start && $0.end > last.end }
                let tooLong = word.end - first.start > options.maxSegmentSeconds
                if pause > options.maxPauseSeconds || crossesGap || endsSentence(last.text) || tooLong {
                    flush()
                }
            }
            if source == .systemAudio, case .speaker(let key) = attrs[index], key.source == source {
                if speakerDurations[key] == nil { speakerOrder.append(key) }
                speakerDurations[key, default: 0] += word.end - word.start
            }
            current.append(word)
        }
        flush()
        return segments
    }

    static func endsSentence(_ text: String) -> Bool {
        var trimmed = Substring(text)
        while let last = trimmed.last, "\"'”’)]".contains(last) { trimmed = trimmed.dropLast() }
        guard let last = trimmed.last else { return false }
        return last == "." || last == "?" || last == "!" || last == "…"
    }

    /// Merges per-source segments into one timeline: by start time, then source order.
    public static func merge(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        let order = Dictionary(uniqueKeysWithValues: CaptureSourceID.allCases.enumerated().map { ($1, $0) })
        return segments.sorted { a, b in
            if a.start != b.start { return a.start < b.start }
            let oa = order[a.source] ?? 0
            let ob = order[b.source] ?? 0
            if oa != ob { return oa < ob }
            return a.id < b.id
        }
    }
}

/// Cross-track echo / speaker-bleed suppression applied during meeting finalization.
public struct EchoSuppression: Sendable, Equatable {
    /// Default on: microphone segments classified as pure speaker bleed are dropped.
    public var enabled: Bool
    public var parameters: EchoBleedClassifier.Parameters

    public init(enabled: Bool = true, parameters: EchoBleedClassifier.Parameters = .default) {
        self.enabled = enabled
        self.parameters = parameters
    }

    public static let disabled = EchoSuppression(enabled: false)
}

extension SegmentBuilder {
    public struct BleedFilterResult: Sendable, Equatable {
        public let kept: [TranscriptSegment]
        /// Microphone segments classified as speaker bleed.
        public let suppressed: [TranscriptSegment]
    }

    /// Drops microphone segments that `analysis` classifies as pure speaker bleed of the system
    /// track. Segments from other sources are always kept; order is preserved.
    public static func suppressingBleed(_ segments: [TranscriptSegment], analysis: EchoBleedAnalysis) -> BleedFilterResult {
        var kept: [TranscriptSegment] = []
        var suppressed: [TranscriptSegment] = []
        kept.reserveCapacity(segments.count)
        for segment in segments {
            if segment.source == .microphone, analysis.classify(start: segment.start, end: segment.end).isBleed {
                suppressed.append(segment)
            } else {
                kept.append(segment)
            }
        }
        return BleedFilterResult(kept: kept, suppressed: suppressed)
    }
}

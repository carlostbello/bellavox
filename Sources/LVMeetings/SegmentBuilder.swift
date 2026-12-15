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

/// Shared sentence boundaries from Hex src/meeting/transcript.rs.
public enum SegmentBuilder {
    public static func segmentID(source: CaptureSourceID, start: Double) -> String {
        let ms = start.isFinite ? Int((start * 1000).rounded(.down)) : 0
        return "\(source.rawValue)-\(ms)"
    }

    public static func build(words input: [TimedWord], attributions: [Attribution], source: CaptureSourceID, gaps: [TimeRange] = []) -> [TranscriptSegment] {
        let aligned = input.enumerated().compactMap { index, word in
            clean(word).map { ($0, index < attributions.count ? attributions[index] : .unknown(source)) }
        }
        let words = aligned.map { $0.0 }
        var usedIDs = Set<String>()
        return sentenceGroups(words, gaps: gaps).map { group in
            let sentence = segment(Array(words[group]), source: source, usedIDs: &usedIDs)
            return labeled(sentence, attributions: aligned[group].map { $0.1 })
        }
    }

    static func clean(_ word: TimedWord) -> TimedWord? {
        let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, word.start.isFinite, word.end.isFinite else { return nil }
        return TimedWord(text: text, start: word.start, end: max(word.start, word.end), confidence: word.confidence)
    }

    static func gaps(_ header: MeetingHeader, source: CaptureSourceID) -> [TimeRange] {
        (header.gaps[source] ?? []).map {
            TimeRange(start: $0.start.seconds(since: header.origin), end: $0.end.seconds(since: header.origin))
        }
    }

    static func sentenceGroups(_ words: [TimedWord], gaps: [TimeRange] = []) -> [Range<Int>] {
        guard let first = words.first else { return [] }
        var groups: [Range<Int>] = []
        var start = 0
        var maxEnd = first.end
        for index in words.indices.dropFirst() {
            let word = words[index]
            if endsSentence(words[index - 1].text) || word.start - maxEnd >= 0.6 - 1e-9
                || gaps.contains(where: { $0.start < word.start && $0.end > maxEnd }) {
                groups.append(start..<index)
                start = index
                maxEnd = word.end
            } else {
                maxEnd = max(maxEnd, word.end)
            }
        }
        groups.append(start..<words.count)
        return groups
    }

    static func endsSentence(_ text: String) -> Bool {
        text.last.map { ".?!。？！".contains($0) } ?? false
    }

    static func segment(_ words: [TimedWord], source: CaptureSourceID, usedIDs: inout Set<String>) -> TranscriptSegment {
        let start = words[0].start
        let prefix = segmentID(source: source, start: start)
        var id = prefix
        var index = 1
        while !usedIDs.insert(id).inserted {
            id = "\(prefix)~\(index)"
            index += 1
        }
        return TranscriptSegment(
            id: id, source: source, attribution: source == .microphone ? DiarizationAlignment.microphone : .unknown(source),
            start: start, end: words.map(\.end).max() ?? start,
            text: joinWords(words), words: words
        )
    }

    /// Hex src/transcription/cjk_spacing.rs join_pieces.
    private static func joinWords(_ words: [TimedWord]) -> String {
        var text = ""
        for word in words {
            if let left = text.unicodeScalars.last, let right = word.text.unicodeScalars.first,
               !widePunctuation(left), !widePunctuation(right), !(spaceless(left) && spaceless(right)) {
                text.append(" ")
            }
            text += word.text
        }
        return text
    }

    private static func spaceless(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30ff, 0x31f0...0x31ff, 0x3400...0x4dbf, 0x4e00...0x9fff,
             0xf900...0xfaff, 0x20000...0x2fa1f: true
        default: widePunctuation(scalar)
        }
    }

    private static func widePunctuation(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3000...0x303f, 0xff01...0xff0f, 0xff1a...0xff20, 0xff3b...0xff40, 0xff5b...0xff65: true
        default: false
        }
    }

    static func labeled(_ segment: TranscriptSegment, attributions: [Attribution]) -> TranscriptSegment {
        guard segment.source == .systemAudio else { return segment }
        var durations: [SpeakerKey: Double] = [:]
        var order: [SpeakerKey] = []
        for (word, attribution) in zip(segment.words, attributions) {
            if case .speaker(let speaker) = attribution, speaker.source == segment.source {
                if durations[speaker] == nil { order.append(speaker) }
                durations[speaker, default: 0] += word.end - word.start
            }
        }
        guard let speaker = order.max(by: { durations[$0, default: 0] < durations[$1, default: 0] }) else { return segment }
        return TranscriptSegment(
            id: segment.id, source: segment.source, attribution: .speaker(speaker), start: segment.start, end: segment.end,
            text: segment.text, words: segment.words
        )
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

    static func isBleed(_ segment: TranscriptSegment, analysis: EchoBleedAnalysis, offset: Double, covered: Double,
                        references: [TranscriptSegment]) -> Bool {
        guard segment.source == .microphone, segment.start >= offset, segment.end <= covered else { return false }
        let start = segment.start - offset, end = segment.end - offset
        if analysis.classify(start: start, end: end).isBleed { return true }
        guard analysis.parameters.suppressPostMuteCopies, segment.words.count >= 4,
              let lag = analysis.copyLagAfterSilence(start: start, end: end) else { return false }
        let words = segment.words.map { MeetingSeam.normalize($0.text) }
        guard !words.contains("") else { return false }
        return references.contains { other in
            guard other.source == .systemAudio, other.start >= offset, other.end <= covered,
                  other.start + lag <= segment.start + 0.5, other.end + lag >= segment.end - 0.5,
                  other.words.count >= words.count else { return false }
            return (0...(other.words.count - words.count)).contains { first in
                let run = other.words[first..<(first + words.count)]
                return abs(other.words[first].start + lag - segment.start) <= 0.5
                    && abs(other.words[run.endIndex - 1].end + lag - segment.end) <= 0.5
                    && run.elementsEqual(words) { MeetingSeam.normalize($0.text) == $1 }
            }
        }
    }
}

extension SegmentBuilder {
    public struct BleedFilterResult: Sendable, Equatable {
        public let kept: [TranscriptSegment]
        /// Microphone segments classified as speaker bleed.
        public let suppressed: [TranscriptSegment]
    }

    /// Drops microphone segments that `analysis` classifies as pure speaker bleed of the system
    /// track. Segments from other sources are always kept; order is preserved.
    public static func suppressingBleed(_ segments: [TranscriptSegment], analysis: EchoBleedAnalysis,
                                       covered: Double = .infinity) -> BleedFilterResult {
        filterBleed(segments, references: segments, analysis: analysis, offset: 0, covered: covered)
    }

    static func filterBleed(_ segments: [TranscriptSegment], references: [TranscriptSegment],
                            analysis: EchoBleedAnalysis, offset: Double, covered: Double) -> BleedFilterResult {
        let groupedDrops = analysis.parameters.reconcileTranscriptEcho
            ? groupedBleed(segments, references: references, analysis: analysis, offset: offset, covered: covered)
            : nil
        var kept: [TranscriptSegment] = []
        var suppressed: [TranscriptSegment] = []
        kept.reserveCapacity(segments.count)
        for segment in segments {
            if groupedDrops?.contains(segment.id)
                ?? EchoSuppression.isBleed(segment, analysis: analysis, offset: offset, covered: covered, references: references) {
                suppressed.append(segment)
            } else {
                kept.append(segment)
            }
        }
        return BleedFilterResult(kept: kept, suppressed: suppressed)
    }

    static let echoGroupGap = 0.7

    private static func echoGroups(_ segments: [TranscriptSegment]) -> [[TranscriptSegment]] {
        var groups: [[TranscriptSegment]] = []
        var group: [TranscriptSegment] = []
        var end: Double = -.infinity
        for segment in segments.sorted(by: { ($0.start, $0.id) < ($1.start, $1.id) }) {
            if let first = group.first, segment.start - end > echoGroupGap || segment.start - first.start >= 10 {
                groups.append(group)
                group = []
                end = -.infinity
            }
            group.append(segment)
            end = max(end, segment.end)
        }
        if !group.isEmpty { groups.append(group) }
        return groups
    }

    private static func groupedBleed(_ segments: [TranscriptSegment], references: [TranscriptSegment],
                                     analysis: EchoBleedAnalysis, offset: Double, covered: Double) -> Set<String> {
        let available = references.filter { $0.source == .systemAudio && $0.start >= offset && $0.end <= covered }
        let aligned = AlignedEcho(available)
        let system = echoGroups(available)
            .map { $0.flatMap(\.words) }
        let microphone = echoGroups(segments.filter { $0.source == .microphone && $0.start >= offset && $0.end <= covered })
        var drops: Set<String> = []
        for group in microphone {
            let signals = group.map { analysis.classify(start: $0.start - offset, end: $0.end - offset) }
            drops.formUnion(aligned.copies(in: group, signals: signals, analysis: analysis, offset: offset))
            let groupStart = group[0].start
            let groupEnd = group.reduce(group[0].end) { max($0, $1.end) }
            let groupSignal = analysis.classify(start: groupStart - offset, end: groupEnd - offset)
            let groupWords = group.flatMap(\.words)
            let groupLag = group.count > 1 && groupWords.count >= 4
                ? echoMatchLag(groupSignal, start: groupStart - offset, end: groupEnd - offset, analysis: analysis)
                : nil
            let groupMatches = groupLag.map {
                matchesEcho(groupWords, start: groupStart - $0, end: groupEnd - $0, references: system)
            } ?? false
            for (sentence, signal) in zip(group, signals) {
                let start = sentence.start - offset
                let end = sentence.end - offset
                if groupMatches, signal.reason == .lowCoupling ||
                    (signal.reason == .explainedBySystem && signal.localFrames == 0) {
                    drops.insert(sentence.id)
                    continue
                }
                // Raw mic energies cannot establish that decoded residual words are copies.
                if !analysis.parameters.reduceReference, sentence.words.count >= 3, groupSignal.speechEvidence == .bleed, signal.reason == .explainedBySystem,
                   signal.localFrames == 0, signal.bleedGainDB <= -6 {
                    drops.insert(sentence.id)
                    continue
                }
                if let lag = echoMatchLag(signal, start: start, end: end, analysis: analysis),
                   matchesEcho(sentence.words, start: sentence.start - lag, end: sentence.end - lag,
                               references: system) {
                    drops.insert(sentence.id)
                }
            }
        }
        return drops
    }

    private static func echoMatchLag(_ signal: EchoBleedDecision, start: Double, end: Double,
                                     analysis: EchoBleedAnalysis) -> Double? {
        if signal.reason == .explainedBySystem, signal.localFrames == 0,
           signal.coupling >= 0.6, signal.bleedGainDB <= -6 {
            return Double(signal.lagFrames) * analysis.microphone.frameSeconds
        }
        // Only an independent, interruption-checked signature can overcome low coupling.
        if signal.reason == .lowCoupling { return analysis.copyLagAfterSilence(start: start, end: end) }
        return nil
    }

    private static func matchesEcho(_ timedWords: [TimedWord], start: Double, end: Double,
                                    references: [[TimedWord]]) -> Bool {
        let words = timedWords.map { MeetingSeam.normalize($0.text) }
        guard words.count >= 3, !words.contains("") else { return false }
        for reference in references {
            guard reference.count >= words.count, let first = reference.first, let last = reference.last,
                  first.start <= start + 0.5, last.end >= end - 0.5 else { continue }
            for index in 0...(reference.count - words.count) {
                let run = reference[index..<(index + words.count)]
                guard abs(reference[index].start - start) <= 0.5,
                      abs(reference[run.endIndex - 1].end - end) <= 0.5 else { continue }
                let differences = zip(words, run).compactMap { word, referenceWord -> (String, String)? in
                    let normalized = MeetingSeam.normalize(referenceWord.text)
                    return word == normalized ? nil : (word, normalized)
                }
                if differences.isEmpty { return true }
                if words.count >= 4, differences.count == 1 {
                    let (a, b) = differences[0]
                    // Allow one narrow plural variation. Arbitrary substitutions, token
                    // reordering and short replies are unsafe evidence of copying.
                    let (short, long) = a.count < b.count ? (a, b) : (b, a)
                    if short.count >= 4, short.allSatisfy({ $0.isASCII && $0.isLetter }),
                       long == short + "s" || long == short + "es" { return true }
                }
            }
        }
        return false
    }
}

import Foundation
import LVCore

/// Hex src/meeting/transcript.rs and src/meeting/transcript/seam.rs.
/// Only the words in the trailing, uncommitted sentences can be replaced.
struct MeetingTrackTranscript {
    let source: CaptureSourceID
    var gaps: [TimeRange] = []
    private(set) var pending: [TimedWord] = []
    private var previous: TranscriptSegment?
    private var usedIDs = Set<String>()

    mutating func accept(_ result: ASRResult, chunk: MeetingChunk) -> [TranscriptSegment] {
        let offset = Double(chunk.start) / CanonicalAudio.sampleRate
        let end = Double(chunk.end) / CanonicalAudio.sampleRate
        var incoming = result.words.compactMap { word -> TimedWord? in
            guard var word = SegmentBuilder.clean(word) else { return nil }
            word.start = min(end, offset + max(0, word.start))
            word.end = min(end, max(word.start, offset + word.end))
            return word
        }.sorted { $0.start < $1.start }

        if chunk.overlap > 0 {
            let overlap = Double(chunk.overlap) / CanonicalAudio.sampleRate
            if let anchor = MeetingSeam.anchor(previous: pending, incoming: incoming, start: offset, overlap: overlap) {
                pending.removeSubrange(anchor.kept...)
                incoming.removeFirst(anchor.skipped)
            } else {
                let seam = offset + overlap / 2
                pending.removeAll { $0.start >= seam }
                incoming.removeAll { $0.start < seam }
                let previousWords = pending.isEmpty
                    ? (previous?.text.split(whereSeparator: \.isWhitespace).map { MeetingSeam.normalize(String($0)) } ?? [])
                    : pending.map { MeetingSeam.normalize($0.text) }
                incoming.removeFirst(MeetingSeam.repeatedPrefix(previousWords, incoming.map { MeetingSeam.normalize($0.text) }))
            }
        }

        var lastStart = pending.last?.start ?? previous?.start ?? 0
        for index in incoming.indices {
            incoming[index].start = max(lastStart, incoming[index].start)
            incoming[index].end = max(incoming[index].start, incoming[index].end)
            lastStart = incoming[index].start
        }
        pending += incoming
        return publish(before: end - Double(chunk.tail) / CanonicalAudio.sampleRate / 2, all: chunk.tail == 0)
    }

    mutating func finish() -> [TranscriptSegment] { publish(before: .infinity, all: true) }

    private mutating func publish(before seam: Double, all: Bool) -> [TranscriptSegment] {
        let groups = SegmentBuilder.sentenceGroups(pending, gaps: gaps)
        var consumed = 0
        var segments: [TranscriptSegment] = []
        for (index, group) in groups.enumerated() {
            let words = pending[group]
            let closed = SegmentBuilder.endsSentence(words.last!.text)
                || (index + 1 < groups.count && pending[groups[index + 1].lowerBound].start < seam)
            guard all || (words.last!.start < seam && closed) else { break }
            let segment = SegmentBuilder.segment(Array(words), source: source, usedIDs: &usedIDs)
            segments.append(segment)
            previous = segment
            consumed = group.upperBound
        }
        pending.removeFirst(consumed)
        return segments
    }
}

/// Hard-cut overlap matching from Hex src/meeting/transcript/seam.rs.
enum MeetingSeam {
    static func anchor(previous: [TimedWord], incoming: [TimedWord], start: Double, overlap: Double) -> (kept: Int, skipped: Int)? {
        let end = start + overlap
        let middle = start + overlap / 2
        let newWords = incoming.enumerated().filter { $0.element.start >= start && $0.element.start < end }
        var best: (distance: Double, kept: Int, skipped: Int)?
        for (kept, old) in previous.enumerated() where old.start >= start && old.start < end {
            let text = normalize(old.text)
            guard !text.isEmpty else { continue }
            for (skipped, word) in newWords where abs(old.start - word.start) <= 0.300 + 1e-9 && normalize(word.text) == text {
                let distance = abs(old.start - middle)
                if best.map({ distance < $0.distance }) ?? true {
                    best = (distance, kept + 1, skipped + 1)
                }
            }
        }
        return best.map { ($0.kept, $0.skipped) }
    }

    static func repeatedPrefix(_ previous: [String], _ next: [String]) -> Int {
        let longest = min(previous.count, next.count, 12)
        guard longest >= 2 else { return 0 }
        for count in stride(from: longest, through: 2, by: -1) {
            if previous.suffix(count).elementsEqual(next.prefix(count)) { return count }
        }
        return 0
    }

    static func normalize(_ word: String) -> String {
        String(word.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }).lowercased()
    }
}

import Foundation
import LVCore
import LVText

public struct TranscriptTurn: Sendable, Equatable, Identifiable {
    public var id: String { segmentIDs[0] }
    public let source: String
    public let speaker: SpeakerKey?
    public let speakerLabel: String
    public let start: Double
    public var end: Double
    public var text: String
    public private(set) var segmentIDs: [String]

    public init(id: String, source: String, speaker: SpeakerKey? = nil, speakerLabel: String, start: Double, end: Double, text: String) {
        self.source = source
        self.speaker = speaker
        self.speakerLabel = speakerLabel
        self.start = start
        self.end = end
        self.text = text
        self.segmentIDs = [id]
    }

    init(_ row: MeetingRow) {
        self.init(id: row.id, source: row.source.rawValue, speaker: row.speaker, speakerLabel: row.speakerLabel,
                  start: row.start, end: row.end, text: row.text)
    }

    init(_ segment: TranscriptSegment) {
        let line = MeetingTranscriptLine(segment)
        self.init(id: segment.id, source: segment.source.rawValue, speaker: line.speaker, speakerLabel: line.speakerLabel ?? "",
                  start: line.start, end: line.end, text: line.text)
    }

    var line: MeetingTranscriptLine {
        MeetingTranscriptLine(start: start, end: end, text: text, speakerLabel: speakerLabel,
                              source: CaptureSourceID(rawValue: source), speaker: speaker)
    }

    fileprivate mutating func append(_ next: Self, text: String) {
        self.text = text
        end = max(end, next.end)
        segmentIDs += next.segmentIDs
    }
}

/// Hex src/meeting/turn.rs. Input is in timeline order; only adjacent entries can form a turn.
public enum TranscriptTurnBuilder {
    public static func build(_ entries: [TranscriptTurn], maxWords: Int? = nil) -> [TranscriptTurn] {
        var turns: [TranscriptTurn] = []
        var currentWords = 0
        for var entry in entries {
            entry.text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let words = maxWords == nil ? 0 : entry.text.split(whereSeparator: \.isWhitespace).count
            if let last = turns.last,
               last.source == entry.source, last.speaker == entry.speaker, last.speakerLabel == entry.speakerLabel,
               (entry.start * 1_000).rounded() - (last.end * 1_000).rounded() <= 3_000,
               maxWords.map({ currentWords + words <= $0 }) ?? true {
                var text = last.text
                var addition = entry.text
                let gapMilliseconds = (entry.start * 1_000).rounded() - (last.end * 1_000).rounded()
                // Hex SEAM_PAUSE_CASING_MS: a sub-500 ms gap is a chunk seam, not a sentence break.
                if gapMilliseconds < 500, !text.isEmpty, !addition.isEmpty,
                   let close = text.trimmingCharacters(in: .whitespaces).last, !")]}".contains(close) {
                    addition = PauseCasing.join(previous: &text, next: addition)
                }
                appendText(addition, to: &text)
                turns[turns.count - 1].append(entry, text: text)
                currentWords += words
            } else {
                turns.append(entry)
                currentWords = words
            }
        }
        return turns
    }

    private static func appendText(_ addition: String, to text: inout String) {
        guard !addition.isEmpty else { return }
        if text.isEmpty {
            text = addition
            return
        }
        if let last = text.last, !last.isWhitespace, !"([{".contains(last),
           let first = addition.first, !first.isWhitespace, !",.?!;:)]}".contains(first) {
            text.append(" ")
        }
        text += addition
    }

}

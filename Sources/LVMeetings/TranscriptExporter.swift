import Foundation
import LVCore

public enum TranscriptExportFormat: String, Sendable, CaseIterable, Identifiable {
    case markdown
    case srt
    case json

    public var id: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .markdown: return "md"
        case .srt: return "srt"
        case .json: return "json"
        }
    }

    public var displayName: String {
        switch self {
        case .markdown: return "Markdown"
        case .srt: return "SRT subtitles"
        case .json: return "JSON"
        }
    }
}

/// Exports the edited transcript (edits overlay applied). Pure; the caller writes the file.
public enum TranscriptExporter {
    public static func export(_ model: MeetingDocumentModel, as format: TranscriptExportFormat) throws -> Data {
        switch format {
        case .markdown: return Data(markdown(model).utf8)
        case .srt: return Data(srt(model).utf8)
        case .json: return try json(model)
        }
    }

    // MARK: Markdown

    public static func markdown(_ model: MeetingDocumentModel) -> String {
        var out = "# \(model.header.title)\n\n"
        out += "Recorded \(isoDate(model.header.createdAt))\n\n"
        if !model.saturatedSources.isEmpty {
            let names = model.saturatedSources.map(MeetingDocumentModel.sourceBadge).joined(separator: ", ")
            out += "> Note: the \(names) track used every speaker slot; some people may share a label.\n\n"
        }
        for row in model.rows {
            out += "**\(row.speakerLabel)** · \(row.sourceBadge) · \(clock(row.start))\n\n"
            out += "\(row.text)\n\n"
        }
        return out
    }

    // MARK: SRT

    public static func srt(_ model: MeetingDocumentModel) -> String {
        var out = ""
        for (index, row) in model.rows.enumerated() {
            let end = max(row.end, row.start + 0.001)
            out += "\(index + 1)\n"
            out += "\(srtTimestamp(row.start)) --> \(srtTimestamp(end))\n"
            out += "\(row.speakerLabel): \(row.text.replacingOccurrences(of: "\n", with: " "))\n\n"
        }
        return out
    }

    // MARK: JSON

    struct ExportSpeaker: Codable, Equatable {
        let id: String
        let label: String
        let source: String
    }

    struct ExportSegment: Codable, Equatable {
        let id: String
        let source: String
        let speaker: String?
        let speakerLabel: String
        let start: Double
        let end: Double
        let text: String
        let edited: Bool
    }

    struct ExportDocument: Codable, Equatable {
        let schemaVersion: Int
        let meetingID: String
        let title: String
        let createdAt: Date
        let asrModel: String?
        let diarizerModel: String?
        let saturatedSources: [String]
        let speakers: [ExportSpeaker]
        let segments: [ExportSegment]
    }

    public static func json(_ model: MeetingDocumentModel) throws -> Data {
        let document = ExportDocument(
            schemaVersion: 1,
            meetingID: model.header.id.description,
            title: model.header.title,
            createdAt: model.header.createdAt,
            asrModel: model.derived.map { "\($0.asrModel.componentId)@\($0.asrModel.revision)" },
            diarizerModel: model.derived?.diarizerModel.map { "\($0.componentId)@\($0.revision)" },
            saturatedSources: model.saturatedSources.map(\.rawValue),
            speakers: model.speakers.map { ExportSpeaker(id: $0.key.description, label: $0.label, source: $0.key.source.rawValue) },
            segments: model.rows.map {
                ExportSegment(id: $0.id, source: $0.source.rawValue, speaker: $0.speaker?.description, speakerLabel: $0.speakerLabel, start: $0.start, end: $0.end, text: $0.text, edited: $0.isTextEdited || $0.isReassigned)
            }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(document)
    }

    // MARK: Plain text and agent prompt

    /// One line per visible row: `[HH:MM:SS] Speaker (Source): text`.
    public static func plainText(_ model: MeetingDocumentModel) -> String {
        model.rows.map { row in
            "[\(clock(row.start))] \(row.speakerLabel) (\(row.sourceBadge)): \(row.text.replacingOccurrences(of: "\n", with: " "))"
        }.joined(separator: "\n")
    }

    /// A ready-to-paste prompt for an AI assistant: instructions, meeting metadata and the
    /// transcript (deleted segments excluded, user edits applied). Built locally; nothing is sent.
    public static func agentPrompt(_ model: MeetingDocumentModel) -> String {
        let speakers = model.speakers.map { "\($0.label) (\($0.sourceBadge))" }.joined(separator: ", ")
        var out = """
        You are helping me follow up on a meeting. Below is a transcript that was recorded and \
        transcribed on my Mac. Speaker labels are automatic estimates; "Mic" is my microphone and \
        "System" is the other participants' audio.

        Please:
        1. Summarize the meeting in a few sentences.
        2. List the decisions that were made.
        3. List action items, with owners and due dates when they were stated.
        4. List open questions or follow-ups.

        Meeting: \(model.header.title)
        Recorded: \(isoDate(model.header.createdAt))

        """
        if !speakers.isEmpty { out += "Speakers: \(speakers)\n" }
        out += "\n<transcript>\n\(plainText(model))\n</transcript>\n"
        return out
    }

    // MARK: Formatting

    static func pad(_ value: Int, _ width: Int) -> String {
        let s = String(value)
        return s.count >= width ? s : String(repeating: "0", count: width - s.count) + s
    }

    /// `HH:MM:SS`.
    public static func clock(_ seconds: Double) -> String {
        let total = seconds.isFinite ? max(0, Int(seconds.rounded(.down))) : 0
        return "\(pad(total / 3600, 2)):\(pad(total % 3600 / 60, 2)):\(pad(total % 60, 2))"
    }

    /// `HH:MM:SS,mmm`.
    public static func srtTimestamp(_ seconds: Double) -> String {
        let ms = seconds.isFinite ? max(0, Int((seconds * 1000).rounded())) : 0
        let h = ms / 3_600_000
        let m = ms % 3_600_000 / 60_000
        let s = ms % 60_000 / 1000
        let milli = ms % 1000
        return "\(pad(h, 2)):\(pad(m, 2)):\(pad(s, 2)),\(pad(milli, 3))"
    }

    static func isoDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

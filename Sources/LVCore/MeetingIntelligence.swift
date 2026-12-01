import Foundation

// Shared value types for meeting intelligence: call detection, calendar context, live chapters
// and generated notes. Producers live in LVCapture (detection, calendar) and LVCleanup (on-device
// generation); LVMeetings consumes them. Every type here is content-bearing and must never be
// logged (see `LVLog`).

// MARK: - Call providers

/// A conferencing service recognised from a desktop app bundle ID, a browser URL or a calendar
/// event's join link.
public enum CallProvider: String, Sendable, Codable, Hashable, CaseIterable {
    case zoom
    case googleMeet
    case microsoftTeams
    case slack
    case faceTime
    case discord
    case webex
    case whatsApp
    case tuple
    case around
    case skype
    case goToMeeting
    case amazonChime
    case jitsi
    case signal
    case telegram

    public var displayName: String {
        switch self {
        case .zoom: return "Zoom"
        case .googleMeet: return "Google Meet"
        case .microsoftTeams: return "Microsoft Teams"
        case .slack: return "Slack"
        case .faceTime: return "FaceTime"
        case .discord: return "Discord"
        case .webex: return "Webex"
        case .whatsApp: return "WhatsApp"
        case .tuple: return "Tuple"
        case .around: return "Around"
        case .skype: return "Skype"
        case .goToMeeting: return "GoTo Meeting"
        case .amazonChime: return "Amazon Chime"
        case .jitsi: return "Jitsi Meet"
        case .signal: return "Signal"
        case .telegram: return "Telegram"
        }
    }
}

// MARK: - Calendar context

public struct MeetingAttendee: Sendable, Codable, Hashable {
    public var name: String?
    /// Address from a `mailto:` participant URL, when present.
    public var email: String?
    public var isOrganizer: Bool
    public var isCurrentUser: Bool
    public init(name: String?, email: String?, isOrganizer: Bool = false, isCurrentUser: Bool = false) {
        self.name = name
        self.email = email
        self.isOrganizer = isOrganizer
        self.isCurrentUser = isCurrentUser
    }

    /// Best human label: name, else email, else nil.
    public var displayName: String? {
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        if let email, !email.isEmpty { return email }
        return nil
    }
}

/// Calendar facts used to pre-populate a meeting (title, attendees) and to coordinate prompts.
public struct MeetingCalendarContext: Sendable, Codable, Equatable {
    /// Stable EventKit identifier (opaque).
    public var eventIdentifier: String
    public var title: String
    public var attendees: [MeetingAttendee]
    public var start: Date
    public var end: Date
    public var provider: CallProvider?
    public var joinURL: URL?
    public init(eventIdentifier: String, title: String, attendees: [MeetingAttendee] = [], start: Date, end: Date, provider: CallProvider? = nil, joinURL: URL? = nil) {
        self.eventIdentifier = eventIdentifier
        self.title = title
        self.attendees = attendees
        self.start = start
        self.end = end
        self.provider = provider
        self.joinURL = joinURL
    }
}

// MARK: - Chapters and notes

/// One live chapter: a contiguous span of the meeting about a single topic.
public struct MeetingChapter: Sendable, Codable, Equatable, Identifiable {
    /// Deterministic: derived from the start time, so re-detection re-anchors the same chapter.
    public let id: String
    public var title: String
    /// Seconds from meeting origin.
    public var startSeconds: Double
    public var endSeconds: Double
    public var summary: String?
    public init(id: String, title: String, startSeconds: Double, endSeconds: Double, summary: String? = nil) {
        self.id = id
        self.title = title
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.summary = summary
    }

    public static func stableID(startSeconds: Double) -> String {
        "chapter-\(Int64((max(startSeconds, 0) * 1000).rounded()))"
    }
}

/// Generated meeting title and short summary. Provisional notes are produced during recording
/// from a partial transcript and replaced after finalization.
public struct MeetingNotes: Sendable, Codable, Equatable {
    public var title: String
    /// At most two sentences; empty for a provisional (title-only) result.
    public var summary: String
    public var generatedAt: Date
    public var isProvisional: Bool
    public init(title: String, summary: String, generatedAt: Date = Date(), isProvisional: Bool) {
        self.title = title
        self.summary = summary
        self.generatedAt = generatedAt
        self.isProvisional = isProvisional
    }
}

/// One settled stretch of transcript text in meeting time, used as chapter/notes input.
public struct MeetingTranscriptLine: Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var text: String
    public init(start: Double, end: Double, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }

    public init(_ segment: TranscriptSegment) {
        self.init(start: segment.start, end: segment.end, text: segment.text)
    }
}

/// One topic-continuity question: did the new window continue the current chapter?
public struct MeetingTopicWindow: Sendable, Equatable {
    /// Title of the chapter in progress; nil when no chapter exists yet.
    public var currentChapterTitle: String?
    /// Tail of the previous window, for continuity (bounded).
    public var previousExcerpt: String
    /// The new window's settled text (bounded).
    public var excerpt: String
    public var windowStart: Double
    public var windowEnd: Double
    public init(currentChapterTitle: String?, previousExcerpt: String, excerpt: String, windowStart: Double, windowEnd: Double) {
        self.currentChapterTitle = currentChapterTitle
        self.previousExcerpt = previousExcerpt
        self.excerpt = excerpt
        self.windowStart = windowStart
        self.windowEnd = windowEnd
    }
}

public enum MeetingTopicJudgement: Sendable, Equatable {
    case continued
    case newChapter(title: String)
}

/// Decides chapter continuity. Implementations never throw; `nil` means "no judgement"
/// (model disabled, unavailable, timed out or produced invalid output).
public protocol MeetingTopicJudging: Sendable {
    func judge(_ window: MeetingTopicWindow) async -> MeetingTopicJudgement?
}

// MARK: - Bounded excerpts

public enum MeetingExcerpt {
    /// Bounded, order-preserving excerpt of transcript lines, one line per row. When the full text
    /// exceeds `maxCharacters`, lines are sampled evenly across the whole span (so a long
    /// meeting's later topics are represented) and any single line is capped at a quarter of
    /// the budget. The result never exceeds `maxCharacters`.
    public static func lines(_ lines: [MeetingTranscriptLine], maxCharacters: Int) -> String {
        guard maxCharacters > 0 else { return "" }
        let texts = lines.map { collapseWhitespace($0.text) }.filter { !$0.isEmpty }
        guard !texts.isEmpty else { return "" }
        let full = texts.joined(separator: "\n")
        if full.count <= maxCharacters { return full }

        let lineCap = max(maxCharacters / 4, 1)
        let capped = texts.map { $0.count > lineCap ? String($0.prefix(lineCap)) : $0 }
        let average = max(capped.reduce(0) { $0 + $1.count + 1 } / capped.count, 1)
        var keep = max(min(maxCharacters / average, capped.count), 1)
        while keep >= 1 {
            let indices = evenlySpaced(count: capped.count, keep: keep)
            let candidate = indices.map { capped[$0] }.joined(separator: "\n")
            if candidate.count <= maxCharacters { return candidate }
            keep -= 1
        }
        return String(capped[0].prefix(maxCharacters))
    }

    /// Head and tail of `text` joined by an ellipsis when it exceeds `maxCharacters`.
    public static func bounded(_ text: String, maxCharacters: Int) -> String {
        guard maxCharacters > 0 else { return "" }
        guard text.count > maxCharacters else { return text }
        guard maxCharacters > 8 else { return String(text.prefix(maxCharacters)) }
        let marker = " … "
        let budget = maxCharacters - marker.count
        let head = budget / 2
        return String(text.prefix(head)) + marker + String(text.suffix(budget - head))
    }

    public static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    static func evenlySpaced(count: Int, keep: Int) -> [Int] {
        guard keep < count else { return Array(0..<count) }
        guard keep > 1 else { return [0] }
        var result: [Int] = []
        for j in 0..<keep {
            let index = Int((Double(j) * Double(count - 1) / Double(keep - 1)).rounded())
            if result.last != index { result.append(index) }
        }
        return result
    }
}

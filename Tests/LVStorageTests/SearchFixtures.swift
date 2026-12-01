import Foundation
import LVCore
@testable import LVStorage

/// Shared corpus for search and MCP tests. All dates are UTC; `fixtureNow` is 2026-12-01T15:30:00Z.
enum SearchFixtures {
    static var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    static func date(_ iso: String) -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: iso)!
    }

    static let fixtureNow = date("2026-12-01T15:30:00Z")

    static let budgetID = MeetingID(UUID(uuidString: "11111111-1111-1111-1111-111111111111")!)
    static let designID = MeetingID(UUID(uuidString: "22222222-2222-2222-2222-222222222222")!)
    static let historyID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!

    /// Header carrying the canonical meeting intelligence (`LVCore.MeetingNotes` / `MeetingChapter`).
    static let budgetHeader = MeetingHeader(
        id: budgetID,
        title: "Quarterly budget review",
        createdAt: date("2026-11-28T10:00:00Z"),
        origin: HostTime(nanos: 1),
        sources: [.microphone, .systemAudio],
        endedAt: date("2026-11-28T11:00:00Z"),
        notes: MeetingNotes(title: "Quarterly budget review", summary: "Action items: finalize the marketing spreadsheet.",
                            generatedAt: date("2026-11-28T11:01:00Z"), isProvisional: false),
        chapters: [
            MeetingChapter(id: MeetingChapter.stableID(startSeconds: 600), title: "Hiring", startSeconds: 600, endSeconds: 900, summary: "Discussed hiring two engineers"),
            MeetingChapter(id: MeetingChapter.stableID(startSeconds: 0), title: "Introductions", startSeconds: 0, endSeconds: 600),
        ]
    )

    static let budget = MeetingRecord(
        header: budgetHeader,
        segments: [
            .init(id: "microphone-0", start: 0, end: 5, speaker: "Ana", source: "microphone", text: "Welcome everyone to the quarterly review."),
            .init(id: "systemAudio-80000", start: 5, end: 12, speaker: "Speaker 2", source: "systemAudio", text: "We overspent on cloud infrastructure last month."),
            .init(id: "microphone-192000", start: 12, end: 20, speaker: "Ana", source: "microphone", text: "Let's discuss hiring for the kubernetes migration."),
        ]
    )

    static let design = MeetingRecord(
        id: designID,
        title: "Design sync",
        createdAt: date("2026-11-30T15:00:00Z"),
        segments: [
            .init(id: "microphone-0", start: 0, end: 4, speaker: "Speaker 1", source: "microphone", text: "The new onboarding flow looks great."),
            .init(id: "systemAudio-64000", start: 4, end: 9, speaker: "Speaker 2", source: "systemAudio", text: "Can we revisit the budget for illustrations?"),
        ]
    )

    static let historyEntry = DictationEntry(id: historyID, createdAt: date("2026-11-29T09:00:00Z"), rawText: "remember to email the budget spreadsheet",
                                             finalText: "Remember to email the budget spreadsheet.", cleanupApplied: false, outcome: "pasted",
                                             durationSeconds: 3, targetBundleID: "com.apple.mail")

    static var meetings: [MeetingRecord] { [budget, design] }

    static func doc(_ text: String, kind: SearchDocument.Kind = .segment, meeting: MeetingID? = nil, date: Date = fixtureNow, speaker: String? = nil) -> SearchDocument {
        SearchDocument(kind: kind, meetingID: meeting, date: date, speaker: speaker, text: text)
    }
}

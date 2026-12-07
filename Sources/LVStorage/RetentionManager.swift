import Foundation
import LVCore

/// Applies the retention settings: dictation history older than `historyRetentionDays` and
/// meetings older than `meetingRetentionDays` are deleted. A value `<= 0` disables purging for
/// that category (keep until deleted by the user). When `meetingAudioRetentionDays > 0`, raw
/// audio tracks of finalized meetings older than that are removed while their transcripts,
/// notes and edits stay. Actively recording meetings are never touched, and nothing outside the
/// data root (e.g. an automatic Markdown export folder) is ever read or deleted.
///
/// Pass the same store instances the app uses; by default new file-backed stores over `paths`
/// are created (they hold no caches, so this is coherent).
public struct RetentionManager: Sendable {
    public let paths: AppPaths
    private let history: any HistoryStoring
    private let meetings: any MeetingStoring

    public init(paths: AppPaths, history: (any HistoryStoring)? = nil, meetings: (any MeetingStoring)? = nil) {
        self.paths = paths
        if let history {
            self.history = history
        } else {
            self.history = JSONHistoryStore(paths: paths)
        }
        if let meetings {
            self.meetings = meetings
        } else {
            self.meetings = FileMeetingStore(paths: paths)
        }
    }

    /// The cutoff date for a retention period, or nil when purging is disabled.
    public static func cutoff(days: Int, now: Date) -> Date? {
        guard days > 0 else { return nil }
        return now.addingTimeInterval(-Double(days) * 86_400)
    }

    public func applyDictationRetention(days: Int, now: Date = Date()) async throws {
        if let cutoff = Self.cutoff(days: days, now: now) {
            try await history.purge(olderThan: cutoff)
        }
    }

    public func apply(_ settings: AppSettings, now: Date = Date()) async throws {
        try await applyDictationRetention(days: settings.historyRetentionDays, now: now)
        if let cutoff = Self.cutoff(days: settings.meetingRetentionDays, now: now) {
            try await meetings.purge(olderThan: cutoff)
        }
        if let cutoff = Self.cutoff(days: settings.meetingAudioRetentionDays, now: now) {
            try await meetings.purgeAudioTracks(olderThan: cutoff)
        }
    }

    /// Explicit "delete everything" action: history and all meetings.
    public func deleteAll() async throws {
        try await history.deleteAll()
        for header in try await meetings.list() {
            try await meetings.delete(header.id)
        }
    }
}

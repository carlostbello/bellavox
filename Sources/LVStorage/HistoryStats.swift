import Foundation
import LVCore

/// Aggregate dictation-history statistics. Pure: computed from a snapshot of entries.
public struct HistoryStats: Sendable, Equatable, Codable {
    /// Key used in `perApp` for entries without a target bundle identifier.
    public static let unknownApp = "unknown"

    public var totalDictations: Int
    /// Words in the delivered (final) text.
    public var totalWords: Int
    /// Characters in the delivered (final) text.
    public var totalCharacters: Int
    public var totalSpeakingSeconds: Double
    /// `totalWords / (totalSpeakingSeconds / 60)`, 0 when no speaking time was recorded.
    public var averageWordsPerMinute: Double
    /// Distinct calendar days with at least one dictation.
    public var activeDays: Int
    /// Consecutive active days ending today, or ending yesterday when today has none yet.
    public var currentStreakDays: Int
    public var longestStreakDays: Int
    /// Dictations per target app bundle identifier (`unknownApp` when not recorded).
    public var perApp: [String: Int]
    public var firstDictationAt: Date?
    public var lastDictationAt: Date?

    public init(totalDictations: Int = 0, totalWords: Int = 0, totalCharacters: Int = 0, totalSpeakingSeconds: Double = 0, averageWordsPerMinute: Double = 0, activeDays: Int = 0, currentStreakDays: Int = 0, longestStreakDays: Int = 0, perApp: [String: Int] = [:], firstDictationAt: Date? = nil, lastDictationAt: Date? = nil) {
        self.totalDictations = totalDictations
        self.totalWords = totalWords
        self.totalCharacters = totalCharacters
        self.totalSpeakingSeconds = totalSpeakingSeconds
        self.averageWordsPerMinute = averageWordsPerMinute
        self.activeDays = activeDays
        self.currentStreakDays = currentStreakDays
        self.longestStreakDays = longestStreakDays
        self.perApp = perApp
        self.firstDictationAt = firstDictationAt
        self.lastDictationAt = lastDictationAt
    }

    /// Per-app counts, most used first (ties by bundle identifier).
    public var topApps: [(bundleID: String, count: Int)] {
        perApp.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    public static func compute(_ entries: [DictationEntry], now: Date = Date(), calendar: Calendar = .current) -> HistoryStats {
        var stats = HistoryStats()
        guard !entries.isEmpty else { return stats }
        var days: Set<Date> = []
        for entry in entries {
            stats.totalDictations += 1
            stats.totalWords += wordCount(entry.finalText)
            stats.totalCharacters += entry.finalText.count
            if entry.durationSeconds.isFinite, entry.durationSeconds > 0 {
                stats.totalSpeakingSeconds += entry.durationSeconds
            }
            let app = entry.targetBundleID.flatMap { $0.isEmpty ? nil : $0 } ?? unknownApp
            stats.perApp[app, default: 0] += 1
            days.insert(calendar.startOfDay(for: entry.createdAt))
            stats.firstDictationAt = min(stats.firstDictationAt ?? entry.createdAt, entry.createdAt)
            stats.lastDictationAt = max(stats.lastDictationAt ?? entry.createdAt, entry.createdAt)
        }
        if stats.totalSpeakingSeconds > 0 {
            stats.averageWordsPerMinute = Double(stats.totalWords) / (stats.totalSpeakingSeconds / 60)
        }
        stats.activeDays = days.count

        // Longest run of consecutive days.
        let sorted = days.sorted()
        var longest = 0
        var run = 0
        var previous: Date?
        for day in sorted {
            if let previous, let next = calendar.date(byAdding: .day, value: 1, to: previous), calendar.isDate(next, inSameDayAs: day) {
                run += 1
            } else {
                run = 1
            }
            longest = max(longest, run)
            previous = day
        }
        stats.longestStreakDays = longest

        // Current streak: walk back from today (or yesterday if today is not active yet).
        let today = calendar.startOfDay(for: now)
        var cursor: Date? = today
        if !days.contains(today) { cursor = calendar.date(byAdding: .day, value: -1, to: today).map(calendar.startOfDay) }
        var streak = 0
        while let day = cursor, days.contains(day) {
            streak += 1
            cursor = calendar.date(byAdding: .day, value: -1, to: day).map(calendar.startOfDay)
        }
        stats.currentStreakDays = streak
        return stats
    }

    /// Whitespace-separated words that contain at least one letter or digit.
    public static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).reduce(0) { count, word in
            word.contains(where: { $0.isLetter || $0.isNumber }) ? count + 1 : count
        }
    }
}

extension JSONHistoryStore {
    /// Removes every entry whose id is in `ids` in one atomic write (no write when none match).
    public func delete(ids: Set<UUID>) async throws {
        guard !ids.isEmpty else { return }
        let items = try loadItems()
        let kept = items.filter { !ids.contains($0.id) }
        if kept.count != items.count { try storeItems(kept) }
    }

    /// Statistics over the whole stored history.
    public func stats(now: Date = Date(), calendar: Calendar = .current) async throws -> HistoryStats {
        HistoryStats.compute(try loadItems(), now: now, calendar: calendar)
    }
}

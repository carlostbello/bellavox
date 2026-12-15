import Foundation
import LVCore

/// Aggregate dictation-history statistics. Pure: computed from a snapshot of entries.
public struct HistoryStats: Sendable, Equatable, Codable {
    /// Key used in `perApp` for entries without a target bundle identifier.
    public static let unknownApp = "unknown"
    public static let defaultTypingWordsPerMinute: Double = 40

    public struct Day: Sendable, Equatable, Codable, Identifiable {
        public let date: Date
        public var id: Date { date }
        public fileprivate(set) var dictations = 0
        public fileprivate(set) var words = 0
        public fileprivate(set) var speakingSeconds: Double = 0
    }

    /// Active days in chronological order.
    public private(set) var daily: [Day] = []
    /// Only words from entries with recorded speaking time contribute to the estimate.
    public private(set) var timedWords = 0

    public func estimatedSecondsSaved(typingWordsPerMinute: Double = defaultTypingWordsPerMinute) -> Double {
        guard typingWordsPerMinute.isFinite, typingWordsPerMinute > 0 else { return 0 }
        let typingSeconds = Double(timedWords) / typingWordsPerMinute * 60
        guard typingSeconds.isFinite else { return 0 }
        return max(0, typingSeconds - totalSpeakingSeconds)
    }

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

    private enum CodingKeys: String, CodingKey {
        case totalDictations, totalWords, totalCharacters, totalSpeakingSeconds, averageWordsPerMinute
        case activeDays, currentStreakDays, longestStreakDays, perApp, firstDictationAt, lastDictationAt
        case daily, timedWords
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        totalDictations = try values.decode(Int.self, forKey: .totalDictations)
        totalWords = try values.decode(Int.self, forKey: .totalWords)
        totalCharacters = try values.decode(Int.self, forKey: .totalCharacters)
        totalSpeakingSeconds = try values.decode(Double.self, forKey: .totalSpeakingSeconds)
        averageWordsPerMinute = try values.decode(Double.self, forKey: .averageWordsPerMinute)
        activeDays = try values.decode(Int.self, forKey: .activeDays)
        currentStreakDays = try values.decode(Int.self, forKey: .currentStreakDays)
        longestStreakDays = try values.decode(Int.self, forKey: .longestStreakDays)
        perApp = try values.decode([String: Int].self, forKey: .perApp)
        firstDictationAt = try values.decodeIfPresent(Date.self, forKey: .firstDictationAt)
        lastDictationAt = try values.decodeIfPresent(Date.self, forKey: .lastDictationAt)
        daily = try values.decodeIfPresent([Day].self, forKey: .daily) ?? []
        timedWords = try values.decodeIfPresent(Int.self, forKey: .timedWords) ?? 0
    }

    /// Per-app counts, most used first (ties by bundle identifier).
    public var topApps: [(bundleID: String, count: Int)] {
        perApp.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    public static func compute(_ entries: [DictationEntry], now: Date = Date(), calendar: Calendar = .current) -> HistoryStats {
        var stats = HistoryStats()
        guard !entries.isEmpty else { return stats }
        var byDay: [Date: Day] = [:]
        for entry in entries {
            stats.totalDictations += 1
            let words = wordCount(entry.finalText)
            let date = calendar.startOfDay(for: entry.createdAt)
            var day = byDay[date, default: Day(date: date)]
            day.dictations += 1
            day.words += words
            stats.totalWords += words
            stats.totalCharacters += entry.finalText.count
            if entry.durationSeconds.isFinite, entry.durationSeconds > 0 {
                stats.totalSpeakingSeconds += entry.durationSeconds
                stats.timedWords += words
                day.speakingSeconds += entry.durationSeconds
            }
            let app = entry.targetBundleID.flatMap { $0.isEmpty ? nil : $0 } ?? unknownApp
            stats.perApp[app, default: 0] += 1
            byDay[date] = day
            stats.firstDictationAt = min(stats.firstDictationAt ?? entry.createdAt, entry.createdAt)
            stats.lastDictationAt = max(stats.lastDictationAt ?? entry.createdAt, entry.createdAt)
        }
        if stats.totalSpeakingSeconds > 0 {
            stats.averageWordsPerMinute = Double(stats.totalWords) / (stats.totalSpeakingSeconds / 60)
        }
        stats.daily = byDay.values.sorted { $0.date < $1.date }
        stats.activeDays = stats.daily.count

        // Longest run of consecutive days.

        var longest = 0
        var run = 0
        var previous: Date?
        for day in stats.daily.map(\.date) {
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
        if byDay[today] == nil { cursor = calendar.date(byAdding: .day, value: -1, to: today).map(calendar.startOfDay) }
        var streak = 0
        while let day = cursor, byDay[day] != nil {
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

import Foundation
import LVCore
import LVStorage

enum HistoryCommand {
    static let help = """
    usage: lvtool history [list|stats] [--since <when>] [--until <when>] [--app <bundle-id>]
                          [--text <query>] [--raw] [--json] [--root <dir>]
           list: [--order newest|oldest] [--limit <count>]
           stats: [--daily] [--top-apps <count>] [--typing-wpm <rate>]

    Dates accept ISO-8601, YYYY-MM-DD, today, yesterday, now, or offsets like 7d and 36h.
    --app matches a bundle ID or 'unknown'. --text matches the displayed text.
    --raw selects raw text for listing and matching. Stats always count final text.
    """

    private struct Options {
        var stats = false
        var since: Date?
        var until: Date?
        var untilExclusive = false
        var app: String?
        var query: String?
        var raw = false
        var json = false
        var oldest = false
        var limit: Int?
        var daily = false
        var topApps = 5
        var typingWPM = HistoryStats.defaultTypingWordsPerMinute
        var root: String?

        func text(_ entry: DictationEntry) -> String { raw ? entry.rawText : entry.finalText }

        func includes(_ entry: DictationEntry) -> Bool {
            let bundleID = entry.targetBundleID.flatMap { $0.isEmpty ? nil : $0 } ?? HistoryStats.unknownApp
            return (since.map { entry.createdAt >= $0 } ?? true)
                && (until.map { untilExclusive ? entry.createdAt < $0 : entry.createdAt <= $0 } ?? true)
                && (app.map { bundleID.caseInsensitiveCompare($0) == .orderedSame } ?? true)
                && (query.map { text(entry).range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil } ?? true)
        }
    }

    private struct Row: Encodable {
        let id: UUID
        let createdAt: Date
        let text: String
        let targetBundleID: String?
        let durationSeconds: Double
        let cleanupApplied: Bool
        let outcome: String

        init(_ entry: DictationEntry, text: String) {
            id = entry.id
            createdAt = entry.createdAt
            self.text = text
            targetBundleID = entry.targetBundleID
            durationSeconds = entry.durationSeconds
            cleanupApplied = entry.cleanupApplied
            outcome = entry.outcome
        }
    }

    private struct AppCount: Encodable {
        let bundleID: String
        let count: Int
    }

    private struct Report: Encodable {
        let totalDictations: Int
        let totalWords: Int
        let totalCharacters: Int
        let totalSpeakingSeconds: Double
        let averageWordsPerMinute: Double
        let activeDays: Int
        let currentStreakDays: Int
        let longestStreakDays: Int
        let firstDictationAt: Date?
        let lastDictationAt: Date?
        let topApps: [AppCount]
        let daily: [HistoryStats.Day]?
        let typingWordsPerMinute: Double
        let estimatedSecondsSaved: Double

        init(stats: HistoryStats, topApps: [AppCount], options: Options) {
            totalDictations = stats.totalDictations
            totalWords = stats.totalWords
            totalCharacters = stats.totalCharacters
            totalSpeakingSeconds = stats.totalSpeakingSeconds
            averageWordsPerMinute = stats.averageWordsPerMinute
            activeDays = stats.activeDays
            currentStreakDays = stats.currentStreakDays
            longestStreakDays = stats.longestStreakDays
            firstDictationAt = stats.firstDictationAt
            lastDictationAt = stats.lastDictationAt
            self.topApps = topApps
            daily = options.daily ? stats.daily : nil
            typingWordsPerMinute = options.typingWPM
            estimatedSecondsSaved = stats.estimatedSecondsSaved(typingWordsPerMinute: options.typingWPM)
        }
    }

    static func run(_ args: [String]) async -> Int32 {
        if args == ["--help"] || args == ["-h"] || args == ["help"]
            || args == ["list", "--help"] || args == ["stats", "--help"]
            || args == ["list", "-h"] || args == ["stats", "-h"] {
            print(help)
            return 0
        }
        let now = Date()
        let calendar = Calendar.current
        guard let options = parse(args, now: now, calendar: calendar) else {
            printError(help)
            return 64
        }

        let paths = resolveAppPaths(options.root.map { ["--root", $0] } ?? [])
        do {
            let entries = try await JSONHistoryStore(paths: paths).all().filter(options.includes)
            if options.stats {
                try printStats(HistoryStats.compute(entries, now: now, calendar: calendar), options: options)
            } else {
                try printList(entries, options: options)
            }
        } catch {
            printError("error: could not read or render BellaVox history (\(type(of: error)))")
            return 6
        }
        return 0
    }

    private static func parse(_ args: [String], now: Date, calendar: Calendar) -> Options? {
        var options = Options()
        var remaining = args[...]
        if remaining.first == "list" || remaining.first == "stats" {
            options.stats = remaining.popFirst() == "stats"
        }
        var seen: Set<String> = []
        while let flag = remaining.popFirst() {
            guard seen.insert(flag).inserted else { return nil }
            switch flag {
            case "--raw":
                options.raw = true
                continue
            case "--json":
                options.json = true
                continue
            case "--daily" where options.stats:
                options.daily = true
                continue
            default: break
            }
            guard let value = remaining.popFirst(), !value.isEmpty, !value.hasPrefix("--") else { return nil }
            switch flag {
            case "--since", "--until":
                let lower = flag == "--since"
                guard let date = SearchDateParser.parse(value, bound: lower ? .lower : .upper, now: now, calendar: calendar),
                      date.timeIntervalSinceReferenceDate.isFinite else { return nil }
                if lower {
                    options.since = date
                } else {
                    let dateText = value.trimmingCharacters(in: .whitespaces).lowercased()
                    let wholeDay = dateText == "today" || dateText == "yesterday" || dateText.count == 10
                        && dateText.split(separator: "-").map(\.count) == [4, 2, 2]
                    options.untilExclusive = wholeDay
                    options.until = wholeDay ? date.addingTimeInterval(0.001) : date
                }
            case "--app": options.app = value
            case "--text": options.query = value
            case "--root": options.root = value
            case "--order" where !options.stats:
                guard value == "newest" || value == "oldest" else { return nil }
                options.oldest = value == "oldest"
            case "--limit" where !options.stats:
                guard let limit = Int(value), limit > 0 else { return nil }
                options.limit = limit
            case "--top-apps" where options.stats:
                guard let count = Int(value), count > 0 else { return nil }
                options.topApps = count
            case "--typing-wpm" where options.stats:
                guard let rate = Double(value), rate.isFinite, rate > 0 else { return nil }
                options.typingWPM = rate
            default: return nil
            }
        }
        if let since = options.since, let until = options.until,
           since > until || (options.untilExclusive && since == until) { return nil }
        return options
    }

    private static func printList(_ entries: [DictationEntry], options: Options) throws {
        let sorted = entries.sorted {
            if $0.createdAt == $1.createdAt { return $0.id.uuidString < $1.id.uuidString }
            return options.oldest ? $0.createdAt < $1.createdAt : $0.createdAt > $1.createdAt
        }
        let rows = sorted.prefix(options.limit ?? sorted.count)
        if options.json {
            try printJSON(rows.map { Row($0, text: options.text($0)) })
        } else if rows.isEmpty {
            print("no dictations")
        } else {
            for row in rows {
                print("\(row.createdAt.ISO8601Format())  \(row.targetBundleID ?? HistoryStats.unknownApp)")
                print(options.text(row))
            }
        }
    }

    private static func printStats(_ stats: HistoryStats, options: Options) throws {
        let apps = stats.topApps.prefix(options.topApps).map { AppCount(bundleID: $0.bundleID, count: $0.count) }
        let saved = stats.estimatedSecondsSaved(typingWordsPerMinute: options.typingWPM)
        if options.json {
            try printJSON(Report(stats: stats, topApps: apps, options: options))
            return
        }
        print("Dictations: \(stats.totalDictations)")
        print("Words: \(stats.totalWords)")
        print("Characters: \(stats.totalCharacters)")
        print(String(format: "Speaking time: %.1f s", stats.totalSpeakingSeconds))
        print(String(format: "Average speed: %.1f wpm", stats.averageWordsPerMinute))
        print(String(format: "Estimated time saved: %.1f s at %.1f typing wpm", saved, options.typingWPM))
        print("Active days: \(stats.activeDays)")
        print("Current streak: \(stats.currentStreakDays) days")
        print("Longest streak: \(stats.longestStreakDays) days")
        if let first = stats.firstDictationAt, let last = stats.lastDictationAt {
            print("First: \(first.ISO8601Format())")
            print("Last: \(last.ISO8601Format())")
        }
        if !apps.isEmpty {
            print("\nTop apps")
            for app in apps { print("\(app.bundleID)  \(app.count)") }
        }
        if options.daily, !stats.daily.isEmpty {
            print("\nDaily activity")
            for day in stats.daily {
                print("\(day.date.formatted(date: .numeric, time: .omitted))  \(day.dictations) dictations  \(day.words) words")
            }
        }
    }

    private static func printJSON<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(value), as: UTF8.self))
    }
}

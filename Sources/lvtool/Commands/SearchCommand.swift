// `lvtool search`: stemmed, typo-tolerant, BM25-ranked search over meetings and dictation history.

import Foundation
import LVCore
import LVStorage

enum SearchCommand {
    static let help = """
    usage: lvtool search <query> [--meeting <id>] [--limit N] [--since <when>] [--until <when>]
                         [--speaker <name>] [--no-history] [--no-fuzzy] [--json] [--root <dir>]

    <when>: ISO-8601 date-time, YYYY-MM-DD, today, yesterday, or relative 30m / 36h / 7d / 2w.
    History is searched unless --meeting or --no-history is given.
    """

    static let valueFlags: Set<String> = ["--meeting", "--limit", "--since", "--until", "--speaker", "--root"]

    static func run(_ args: [String], queryText: String? = nil, tag: String? = nil) async -> Int32 {
        if hasFlag(args, "--help") || hasFlag(args, "-h") {
            print(help)
            return 0
        }
        let text = queryText ?? positionalArgs(args, valueFlags: valueFlags).joined(separator: " ")
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else {
            printError(help)
            return 64
        }
        var query = SearchQuery(text)
        query.fuzzy = !hasFlag(args, "--no-fuzzy")
        if let raw = argValue(args, "--meeting") {
            guard let uuid = UUID(uuidString: raw) else {
                printError("error: --meeting must be a meeting UUID")
                return 64
            }
            query.meetingID = MeetingID(uuid)
        }
        if let raw = argValue(args, "--limit") {
            guard let n = Int(raw), n > 0 else {
                printError("error: --limit must be a positive integer")
                return 64
            }
            query.limit = n
        }
        for (flag, bound) in [("--since", SearchDateParser.Bound.lower), ("--until", .upper)] {
            guard let raw = argValue(args, flag) else { continue }
            guard let date = SearchDateParser.parse(raw, bound: bound) else {
                printError("error: \(flag) is not a recognized date (ISO-8601, YYYY-MM-DD, today, yesterday, 7d, 36h)")
                return 64
            }
            if bound == .lower { query.since = date } else { query.until = date }
        }
        query.speaker = argValue(args, "--speaker")

        let corpus = StorageCorpus(paths: resolveAppPaths(args))
        let hits: [SearchHit]
        do {
            let meetings: [MeetingRecord]
            if let id = query.meetingID {
                meetings = try await corpus.meeting(id).map { [$0] } ?? []
            } else {
                meetings = try await corpus.meetings()
            }
            let includeHistory = query.meetingID == nil && tag == nil && !hasFlag(args, "--no-history") && query.speaker == nil
            let history = includeHistory ? try await corpus.history() : []
            let matching = meetings.filter { MeetingTagQuery.matches($0, tag: tag) }
            hits = TranscriptSearchIndex(meetings: matching, history: history).search(query)
        } catch {
            printError("error: could not read BellaVox data (\(type(of: error)))")
            return 6
        }

        if hasFlag(args, "--json") {
            let value: MCPValue = ["query": .string(text), "hits": .array(hits.map(MCPServer.hitJSON)), "count": .int(hits.count)]
            print(value.serialized(pretty: true))
            return 0
        }
        if hits.isEmpty {
            print("no matches")
            return 0
        }
        for hit in hits {
            let d = hit.document
            var location: String
            if let id = d.meetingID {
                location = "meeting \(id.description.prefix(8))"
                if let start = d.start { location += " \(MCPServer.timestamp(start))" }
                if let title = d.meetingTitle, !title.isEmpty { location += " \"\(title)\"" }
            } else {
                location = "dictation \(d.date.ISO8601Format())"
            }
            let speaker = d.speaker.map { "\($0): " } ?? ""
            print(String(format: "%7.3f  [%@] %@", hit.score, d.kind.rawValue, location))
            print("         \(speaker)\(hit.snippet)")
        }
        return 0
    }
}

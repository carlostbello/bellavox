// `lvtool meetings`: read-only terminal mirror of the MCP server (list / tags / show / chapters / notes /
// search), including meetings that are recording right now (provisional live drafts).
//
// Strictly read-only: it reads headers, transcripts, edits and rolling drafts through
// `StorageCorpus` and never creates, modifies or deletes anything under the data root.
// Meetings are named by `latest`, a full UUID (or `localvoice-meeting://<uuid>`), or a unique
// prefix of at least six characters. JSON output mirrors the MCP tools field for field.
//
// Exit codes: 0 success, 64 usage / bad arguments / unknown, ambiguous or invalid meeting
// selector, 6 data could not be read.

import Foundation
import LVCore
import LVStorage

enum MeetingsCommand {
    static let help = """
    usage: lvtool meetings <command> [options]

    commands:
      list     [--since <when>] [--until <when>] [--query <text>] [--tag <name>] [--limit N]
               [--include-in-progress | --final-only] [--json]
      tags list [--prefix <text>] [--json]
      show     <meeting> [--from <t>] [--to <t>] [--cursor <c>] [--speaker <name>]
               [--chapter <n>] [--max-chars <n>] [--md | --json | --srt | --vtt]
      chapters <meeting> [--json]
      notes    <meeting> [--json]
      search   <query> [--meeting <meeting>] [--limit N] [--since <when>] [--until <when>]
               [--speaker <name>] [--tag <name>] [--no-fuzzy] [--include-history] [--json]

    every command also takes --root <dir> (default $LV_DATA_DIR, else
    ~/Library/Application Support/LocalVoice). Nothing under the data root is ever written.

    <meeting>  latest (newest meeting, including one recording now), a meeting UUID, or a unique
               prefix of at least 6 characters (the short id shown by `list`).
    <when>     ISO-8601 date-time, YYYY-MM-DD, today, yesterday, or relative 30m / 36h / 7d / 2w.
    <t>        seconds (90), mm:ss (01:30) or h:mm:ss (1:02:03).

    list       newest first (by relevance with --query); default limit 20, at most 200.
               --final-only keeps finalized meetings only (no live or interrupted drafts).
    show       Markdown by default. A meeting that is still recording serves its provisional
               live draft. Every read prints a next_cursor: pass it back with --cursor to get only
               newer speech; a cursor reset (finalized, edited, revised draft) replays the
               requested range from its start: discard what you had and rebuild from it. --max-chars (500-200000, default 20000 with --cursor) pages whole
               segments. --chapter N (1-based, see `chapters`) cannot be combined with
               --from / --to / --cursor.
    --tag      exact label, ignoring case. Search with --tag only considers meetings.
    search     meetings only unless --include-history.

    exit codes: 0 success, 64 usage or unknown / ambiguous meeting, 6 data unreadable
    """

    static func run(_ args: [String]) async -> Int32 {
        guard let command = args.first else {
            printError(help)
            return 64
        }
        let rest = Array(args.dropFirst())
        if hasFlag(rest, "--help") || hasFlag(rest, "-h") {
            print(help)
            return 0
        }
        do {
            switch command {
            case "list": try await list(rest)
            case "tags": try await tags(rest)
            case "show": try await show(rest)
            case "chapters": try await chapters(rest)
            case "notes": try await notes(rest)
            case "search": return try await search(rest)
            case "help", "--help", "-h":
                print(help)
            default:
                throw CommandError.usage("unknown meetings command '\(command)'\n\n\(help)")
            }
            return 0
        } catch let error as CommandError {
            printError(error.message)
            return error.status
        } catch {
            printError(CommandError.storage(error).message)
            return 6
        }
    }

    // MARK: - Errors and argument parsing

    struct CommandError: Error {
        let status: Int32
        let message: String

        static func usage(_ message: String) -> CommandError {
            CommandError(status: 64, message: "error: " + message)
        }

        static func storage(_ error: any Error) -> CommandError {
            CommandError(status: 6, message: "error: could not read BellaVox data (\(type(of: error)))")
        }
    }

    struct ParsedArgs {
        var values: [String: String] = [:]
        var flags: Set<String> = []
        var positionals: [String] = []

        func has(_ flag: String) -> Bool { flags.contains(flag) }
    }

    static let commonValueFlags: Set<String> = ["--root"]

    /// Strict parser: unknown flags, missing values and repeated flags are usage errors.
    /// Accepts `--flag value` and `--flag=value`; `--` ends option parsing.
    static func parse(_ args: [String], valueFlags: Set<String>, boolFlags: Set<String>) throws -> ParsedArgs {
        let valueFlags = valueFlags.union(commonValueFlags)
        var parsed = ParsedArgs()
        var index = 0
        var optionsEnded = false
        while index < args.count {
            let arg = args[index]
            index += 1
            if optionsEnded || !arg.hasPrefix("--") {
                parsed.positionals.append(arg)
                continue
            }
            if arg == "--" {
                optionsEnded = true
                continue
            }
            var name = arg
            var inlineValue: String?
            if let eq = arg.firstIndex(of: "=") {
                name = String(arg[..<eq])
                inlineValue = String(arg[arg.index(after: eq)...])
            }
            if valueFlags.contains(name) {
                guard parsed.values[name] == nil else { throw CommandError.usage("\(name) given more than once") }
                if let inlineValue {
                    parsed.values[name] = inlineValue
                } else {
                    guard index < args.count else { throw CommandError.usage("\(name) needs a value") }
                    if ["--tag", "--prefix"].contains(name), args[index].hasPrefix("--") {
                        throw CommandError.usage("\(name) needs a value")
                    }
                    parsed.values[name] = args[index]
                    index += 1
                }
            } else if boolFlags.contains(name) {
                guard inlineValue == nil else { throw CommandError.usage("\(name) does not take a value") }
                parsed.flags.insert(name)
            } else {
                throw CommandError.usage("unknown option \(name) (see `lvtool meetings --help`)")
            }
        }
        return parsed
    }

    static func corpus(_ parsed: ParsedArgs) -> StorageCorpus {
        if let root = parsed.values["--root"] {
            return StorageCorpus(paths: AppPaths(root: URL(fileURLWithPath: root, isDirectory: true)))
        }
        return StorageCorpus(paths: resolveAppPaths([]))
    }

    /// The single `<meeting>` positional.
    static func selector(_ parsed: ParsedArgs, command: String) throws -> String {
        guard parsed.positionals.count == 1, let selector = parsed.positionals.first else {
            throw CommandError.usage("`lvtool meetings \(command)` needs exactly one meeting (latest, a UUID, or a 6+ character prefix)")
        }
        return selector
    }

    static func positiveInt(_ parsed: ParsedArgs, _ flag: String) throws -> Int? {
        guard let raw = parsed.values[flag] else { return nil }
        guard let n = Int(raw.trimmingCharacters(in: .whitespaces)), n > 0 else {
            throw CommandError.usage("\(flag) must be a positive integer")
        }
        return n
    }

    static func timeOffset(_ parsed: ParsedArgs, _ flag: String) throws -> Double? {
        guard let raw = parsed.values[flag] else { return nil }
        guard let seconds = MCPServer.parseTimeOffset(raw) else {
            throw CommandError.usage("\(flag) must be seconds (90) or a timestamp like 01:30 or 1:02:03")
        }
        return seconds
    }

    // MARK: - Meeting resolution

    static func resolve(_ selector: String, in corpus: StorageCorpus) async throws -> MeetingID {
        let resolution: StorageCorpus.Resolution
        do {
            resolution = try await corpus.resolveMeetingID(selector)
        } catch {
            throw CommandError.storage(error)
        }
        switch resolution {
        case .found(let id):
            return id
        case .notFound:
            throw CommandError.usage("no meeting matches '\(selector)' (see `lvtool meetings list`)")
        case .invalid:
            throw CommandError.usage("'\(selector)' is not a meeting: use latest, a meeting UUID, or a unique prefix of at least \(StorageCorpus.minPrefixLength) characters")
        case .ambiguous(let ids):
            let headers = (try? await corpus.store.list()) ?? []
            let titles = Dictionary(headers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let lines = ids.map { id -> String in
                guard let header = titles[id] else { return "  \(id.description)" }
                return "  \(id.description)  \(localDate(header.createdAt))  \(displayTitle(header.title))"
            }
            throw CommandError.usage("'\(selector)' matches \(ids.count) meetings; use more characters:\n" + lines.joined(separator: "\n"))
        }
    }

    static func loadMeeting(_ selector: String, in corpus: StorageCorpus) async throws -> MeetingRecord {
        let id = try await resolve(selector, in: corpus)
        let record: MeetingRecord?
        do {
            record = try await corpus.meeting(id)
        } catch {
            throw CommandError.storage(error)
        }
        guard let record else { throw CommandError.usage("no meeting matches '\(selector)'") }
        return record
    }

    // MARK: - Tags

    static func tagFilter(_ parsed: ParsedArgs) throws -> String? {
        guard let tag = parsed.values["--tag"] else { return nil }
        guard let label = tag.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
            throw CommandError.usage("--tag needs a non-empty label")
        }
        return label
    }

    static func tags(_ args: [String]) async throws {
        guard args.first == "list" else {
            throw CommandError.usage("use `lvtool meetings tags list [--prefix <text>] [--json]`")
        }
        let parsed = try parse(Array(args.dropFirst()), valueFlags: ["--prefix"], boolFlags: ["--json"])
        guard parsed.positionals.isEmpty else {
            throw CommandError.usage("unexpected argument '\(parsed.positionals[0])' (use --prefix <text> to filter)")
        }
        let catalog = try await MeetingTagQuery.catalog(corpus(parsed).meetings(), prefix: parsed.values["--prefix"])
        if parsed.has("--json") {
            print(catalog.serialized(pretty: true))
        } else if case .array(let rows)? = catalog["tags"] {
            if rows.isEmpty { print("no tags") }
            for row in rows {
                if let name = row["name"]?.stringValue, case .int(let count)? = row["meetings"] {
                    print("\(name) (\(count))")
                }
            }
        }
    }

    // MARK: - list

    static func list(_ args: [String]) async throws {
        let parsed = try parse(args, valueFlags: ["--since", "--until", "--query", "--tag", "--limit"],
                               boolFlags: ["--include-in-progress", "--final-only", "--json"])
        guard parsed.positionals.isEmpty else {
            throw CommandError.usage("unexpected argument '\(parsed.positionals[0])' (use --query <text> to filter)")
        }
        if parsed.has("--include-in-progress"), parsed.has("--final-only") {
            throw CommandError.usage("--include-in-progress and --final-only cannot be combined")
        }
        var since: Date?
        var until: Date?
        for (flag, bound) in [("--since", SearchDateParser.Bound.lower), ("--until", .upper)] {
            guard let raw = parsed.values[flag] else { continue }
            guard let date = SearchDateParser.parse(raw, bound: bound) else {
                throw CommandError.usage("\(flag) is not a recognized date (ISO-8601, YYYY-MM-DD, today, yesterday, 7d, 36h)")
            }
            if bound == .lower { since = date } else { until = date }
        }
        let limit = min(try positiveInt(parsed, "--limit") ?? 20, 200)
        let query = parsed.values["--query"]?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let finalOnly = parsed.has("--final-only")
        let tag = try tagFilter(parsed)

        let all: [MeetingRecord]
        do {
            all = try await corpus(parsed).meetings()
        } catch {
            throw CommandError.storage(error)
        }
        // Same filtering and ordering as MCP `list_meetings`; --final-only additionally drops
        // interrupted drafts and meetings without a transcript.
        var meetings = all.filter { m in
            if finalOnly, m.inProgress || m.transcriptState != .final { return false }
            if let since, m.createdAt < since { return false }
            if let until, m.createdAt > until { return false }
            return MeetingTagQuery.matches(m, tag: tag)
        }
        if let query {
            let hits = TranscriptSearchIndex(meetings: meetings).search(SearchQuery(query, limit: SearchQuery.maxLimit))
            var best: [MeetingID: Double] = [:]
            for hit in hits { if let id = hit.meetingID { best[id] = max(best[id] ?? 0, hit.score) } }
            meetings = meetings.filter { best[$0.id] != nil }.sorted {
                let a = best[$0.id] ?? 0, b = best[$1.id] ?? 0
                return a != b ? a > b : $0.createdAt > $1.createdAt
            }
        } else {
            meetings.sort { $0.createdAt > $1.createdAt }
        }
        let page = Array(meetings.prefix(limit))

        if parsed.has("--json") {
            let value: MCPValue = ["meetings": .array(page.map(MCPServer.summary)), "count": .int(page.count), "total": .int(meetings.count)]
            print(value.serialized(pretty: true))
            return
        }
        guard !page.isEmpty else {
            print("no meetings")
            return
        }
        let rows = page.map { m -> [String] in
            var length = MCPServer.timestamp(m.isProvisional ? (m.coveredSeconds ?? m.durationSeconds ?? 0) : (m.durationSeconds ?? m.coveredSeconds ?? 0))
            if m.isProvisional { length += "*" }
            return [String(m.id.description.prefix(8)).lowercased(), statusLabel(m), localDate(m.createdAt), length,
                    String(m.segments.count), m.tags.joined(separator: ", "), displayTitle(m.title)]
        }
        let headerRow = ["ID", "STATUS", "STARTED", "LENGTH", "SEGS", "TAGS", "TITLE"]
        let widths = (0..<headerRow.count - 1).map { column in
            ([headerRow] + rows).map { $0[column].count }.max() ?? 0
        }
        for row in [headerRow] + rows {
            var line = ""
            for (column, cell) in row.enumerated() {
                if column == row.count - 1 {
                    line += cell
                } else if column == 4 {
                    line += String(repeating: " ", count: widths[column] - cell.count) + cell + "  "
                } else {
                    line += cell + String(repeating: " ", count: widths[column] - cell.count) + "  "
                }
            }
            print(line)
        }
        var footer: [String] = []
        if meetings.count > page.count { footer.append("showing \(page.count) of \(meetings.count) (use --limit)") }
        if page.contains(where: \.isProvisional) { footer.append("* transcribed so far (provisional draft)") }
        if !footer.isEmpty { print("\n" + footer.joined(separator: "\n")) }
    }

    static func statusLabel(_ m: MeetingRecord) -> String {
        switch m.transcriptState {
        case .inProgress: return "[LIVE]"
        case .interrupted: return "[INTERRUPTED]"
        case .final: return m.inProgress ? "[LIVE]" : "[FINAL]"
        case .none: return m.inProgress ? "[LIVE]" : "[NO TRANSCRIPT]"
        }
    }

    // MARK: - show

    enum ShowFormat { case markdown, json, srt, vtt }

    static func show(_ args: [String]) async throws {
        let parsed = try parse(args, valueFlags: ["--from", "--to", "--cursor", "--speaker", "--chapter", "--max-chars"],
                               boolFlags: ["--md", "--json", "--srt", "--vtt"])
        let selector = try selector(parsed, command: "show")
        let formats: [(String, ShowFormat)] = [("--md", .markdown), ("--json", .json), ("--srt", .srt), ("--vtt", .vtt)]
        let chosen = formats.filter { parsed.has($0.0) }
        guard chosen.count <= 1 else {
            throw CommandError.usage("choose one output format: " + chosen.map(\.0).joined(separator: ", ") + " given")
        }
        let format = chosen.first?.1 ?? .markdown

        var start = try timeOffset(parsed, "--from")
        var end = try timeOffset(parsed, "--to")
        if let start, let end, end < start { throw CommandError.usage("--to must not be before --from") }
        let cursor = parsed.values["--cursor"]?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if parsed.values["--cursor"] != nil, cursor == nil { throw CommandError.usage("--cursor needs a value") }
        let speaker = parsed.values["--speaker"]?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let chapterNumber = try positiveInt(parsed, "--chapter")
        if parsed.values["--chapter"] != nil, start != nil || end != nil || cursor != nil {
            throw CommandError.usage("--chapter cannot be combined with --from, --to or --cursor")
        }
        let explicitMaxChars = try positiveInt(parsed, "--max-chars")
        if let n = explicitMaxChars, !(TranscriptPaging.minMaxChars...TranscriptPaging.maxMaxChars).contains(n) {
            throw CommandError.usage("--max-chars must be between \(TranscriptPaging.minMaxChars) and \(TranscriptPaging.maxMaxChars)")
        }
        // Paged only when asked: a cursor read defaults to the MCP budget; a plain read is whole.
        let maxChars = explicitMaxChars ?? (cursor != nil ? TranscriptPaging.defaultMaxChars : Int.max)

        let meeting = try await loadMeeting(selector, in: corpus(parsed))
        var chapter: (number: Int, chapter: MeetingChapter)?
        if let chapterNumber {
            guard chapterNumber <= meeting.chapters.count else {
                let count = meeting.chapters.count
                throw CommandError.usage("--chapter \(chapterNumber) is out of range: this meeting has \(count) chapter\(count == 1 ? "" : "s")")
            }
            let c = meeting.chapters[chapterNumber - 1]
            chapter = (chapterNumber, c)
            start = c.startSeconds
            // Rows starting inside [start, end); the last chapter also keeps a row starting
            // exactly at its end (as `TranscriptExporter.sectionMarkdown` does).
            end = chapterNumber == meeting.chapters.count ? c.endSeconds.nextUp : c.endSeconds
        }

        let slice: TranscriptSlice
        do {
            slice = try MCPServer.sliceTranscript(meeting: meeting, start: start, end: end, speaker: speaker, cursor: cursor, maxChars: maxChars)
        } catch TranscriptSliceError.invalidCursor {
            throw CommandError.usage("--cursor is not valid; omit it to read from the start (or use --from)")
        } catch TranscriptSliceError.invalidRange {
            throw CommandError.usage("--to must not be before --from")
        }

        switch format {
        case .json:
            print(transcriptJSON(meeting, slice).serialized(pretty: true))
        case .markdown:
            print(transcriptMarkdown(meeting, slice, end: end, speaker: speaker, chapter: chapter), terminator: "")
        case .srt:
            print(srt(slice.segments), terminator: "")
            subtitleNotes(meeting, slice)
        case .vtt:
            print(vtt(slice.segments), terminator: "")
            subtitleNotes(meeting, slice)
        }
    }

    /// Field-for-field copy of MCP `get_transcript`.
    static func transcriptJSON(_ meeting: MeetingRecord, _ slice: TranscriptSlice) -> MCPValue {
        [
            "meeting_id": .string(meeting.id.description),
            "title": .string(meeting.title),
            "segments": .array(slice.segments.map(segmentJSON)),
            "count": .int(slice.segments.count),
            "in_progress": .bool(meeting.inProgress),
            "transcript_state": .string(meeting.transcriptState.rawValue),
            "is_provisional": .bool(meeting.isProvisional),
            "covered_seconds": meeting.coveredSeconds.map { .double(rounded($0)) } ?? .null,
            "generation": .string(meeting.generation),
            "revision": .int(meeting.revision),
            "has_more": .bool(slice.hasMore),
            "next_cursor": .string(slice.nextCursor),
            "cursor_reset": .bool(slice.cursorReset),
            "cursor_reset_reason": slice.cursorResetReason.map { .string($0) } ?? .null,
            "rolling_error": meeting.rollingError.map { .string($0) } ?? .null,
        ]
    }

    static func segmentJSON(_ s: MeetingRecord.Segment) -> MCPValue {
        [
            "segment_id": .string(s.id),
            "segment_ids": .array(s.segmentIDs.map(MCPValue.string)),
            "start_seconds": .double(rounded(s.start)),
            "end_seconds": .double(rounded(s.end)),
            "timestamp": .string(MCPServer.timestamp(s.start)),
            "speaker": .string(s.speaker),
            "source": .string(s.source),
            "text": .string(s.text),
        ]
    }

    static func transcriptMarkdown(_ m: MeetingRecord, _ slice: TranscriptSlice, end: Double?, speaker: String?,
                                   chapter: (number: Int, chapter: MeetingChapter)?) -> String {
        var lines: [String] = ["# \(displayTitle(m.title))", ""]
        lines.append("- Meeting ID: \(m.id.description)")
        lines.append("- Started: \(m.createdAt.ISO8601Format())")
        lines.append("- Status: \(statusText(m))")
        if let chapter {
            let c = chapter.chapter
            lines.append("- Chapter \(chapter.number): \(c.title) [\(MCPServer.timestamp(c.startSeconds))–\(MCPServer.timestamp(c.endSeconds))]")
        } else if slice.appliedStartSeconds != nil || end != nil {
            let from = slice.appliedStartSeconds.map(MCPServer.timestamp) ?? "start"
            let to = end.map(MCPServer.timestamp) ?? "end"
            lines.append("- Range: \(from) – \(to)")
        }
        if let speaker { lines.append("- Speaker filter: \(speaker)") }
        if m.isProvisional {
            lines.append("")
            var banner = "> **Provisional draft.** "
            if let covered = m.coveredSeconds { banner += "Transcribed through \(MCPServer.timestamp(covered)). " }
            banner += m.inProgress
                ? "The meeting is still recording: text may change and is replaced by the final transcript after it stops."
                : "Recording stopped before the final transcript was made: text may change when it is finalized."
            lines.append(banner)
            if let error = m.rollingError { lines += [">", "> Live transcription issue: \(error)"] }
        }
        lines.append("")
        if slice.segments.isEmpty {
            lines.append(m.isProvisional && m.segments.isEmpty ? "_No settled speech yet._" : "_No transcript segments match._")
        } else {
            for s in slice.segments {
                lines.append("**[\(MCPServer.timestamp(s.start))] \(s.speaker):** \(s.text)")
                lines.append("")
            }
            lines.removeLast()
        }
        lines += ["", "---", ""]
        if slice.cursorReset {
            let reason = slice.cursorResetReason ?? "reset"
            lines.append("cursor reset (\(reason)): the transcript changed since that cursor. The segments above replay the requested range from its start: discard what you had from earlier reads and rebuild from them\(slice.hasMore ? " (more pages follow)" : "").")
        }
        if slice.hasMore {
            let remaining = slice.totalMatching - slice.segments.count
            lines.append("has_more: \(remaining) more segment\(remaining == 1 ? "" : "s") match; continue with --cursor \(slice.nextCursor)")
        } else {
            lines.append("next_cursor: \(slice.nextCursor) (pass it as --cursor to read only newer speech)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func statusText(_ m: MeetingRecord) -> String {
        switch statusLabel(m) {
        case "[LIVE]": return m.isProvisional ? "Recording in progress (provisional live draft)" : "Recording in progress"
        case "[INTERRUPTED]": return "Interrupted before finalize (provisional draft)"
        case "[FINAL]": return "Final"
        default: return "No transcript"
        }
    }

    /// Paging / provisional hints for subtitle output, on stderr so stdout stays a clean file.
    static func subtitleNotes(_ m: MeetingRecord, _ slice: TranscriptSlice) {
        if m.isProvisional {
            let covered = m.coveredSeconds.map { " through \(MCPServer.timestamp($0))" } ?? ""
            printError("note: provisional draft\(covered); it may change before the final transcript")
        }
        if let reason = slice.cursorResetReason { printError("note: cursor reset (\(reason)); this output replays the requested range from its start: discard what you had and rebuild") }
        if slice.hasMore { printError("note: more segments match; continue with --cursor \(slice.nextCursor)") }
    }

    static func srt(_ segments: [MeetingRecord.Segment]) -> String {
        var out = ""
        for (index, s) in segments.enumerated() {
            let end = max(s.end, s.start + 0.001)
            out += "\(index + 1)\n"
            out += "\(srtTimestamp(s.start)) --> \(srtTimestamp(end))\n"
            out += "\(s.speaker): \(singleLine(s.text))\n\n"
        }
        return out
    }

    static func vtt(_ segments: [MeetingRecord.Segment]) -> String {
        var out = "WEBVTT\n\n"
        for (index, s) in segments.enumerated() {
            let end = max(s.end, s.start + 0.001)
            out += "\(index + 1)\n"
            out += "\(srtTimestamp(s.start).replacingOccurrences(of: ",", with: ".")) --> \(srtTimestamp(end).replacingOccurrences(of: ",", with: "."))\n"
            out += "<v \(vttEscape(s.speaker))>\(vttEscape(singleLine(s.text)))\n\n"
        }
        return out
    }

    /// `HH:MM:SS,mmm`.
    static func srtTimestamp(_ seconds: Double) -> String {
        let ms = seconds.isFinite ? max(0, Int((seconds * 1000).rounded())) : 0
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms % 3_600_000 / 60_000, ms % 60_000 / 1000, ms % 1000)
    }

    static func vttEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    static func singleLine(_ text: String) -> String {
        text.components(separatedBy: .newlines).joined(separator: " ")
    }

    // MARK: - chapters

    static func chapters(_ args: [String]) async throws {
        let parsed = try parse(args, valueFlags: [], boolFlags: ["--json"])
        let meeting = try await loadMeeting(try selector(parsed, command: "chapters"), in: corpus(parsed))
        if parsed.has("--json") {
            // Field-for-field copy of MCP `get_chapters`.
            let value: MCPValue = [
                "meeting_id": .string(meeting.id.description),
                "title": .string(meeting.title),
                "chapters": .array(meeting.chapters.map { c in
                    [
                        "id": .string(c.id),
                        "title": .string(c.title),
                        "start_seconds": .double(rounded(c.startSeconds)),
                        "end_seconds": .double(rounded(c.endSeconds)),
                        "timestamp": .string(MCPServer.timestamp(c.startSeconds)),
                        "summary": c.summary.map { .string($0) } ?? .null,
                    ]
                }),
                "count": .int(meeting.chapters.count),
            ]
            print(value.serialized(pretty: true))
            return
        }
        let count = meeting.chapters.count
        var header = "\(displayTitle(meeting.title)) (\(shortID(meeting.id))) — \(count) chapter\(count == 1 ? "" : "s")"
        if meeting.isProvisional, count > 0 { header += " (live, may change)" }
        print(header)
        guard count > 0 else {
            print("no chapters")
            return
        }
        let numberWidth = String(count).count
        for (index, c) in meeting.chapters.enumerated() {
            let number = String(index + 1)
            let padded = String(repeating: " ", count: numberWidth - number.count) + number
            print("  \(padded). \(MCPServer.timestamp(c.startSeconds))–\(MCPServer.timestamp(c.endSeconds))  \(c.title)")
            if let summary = c.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                print(String(repeating: " ", count: numberWidth + 4) + singleLine(summary))
            }
        }
    }

    // MARK: - notes

    static func notes(_ args: [String]) async throws {
        let parsed = try parse(args, valueFlags: [], boolFlags: ["--json"])
        let meeting = try await loadMeeting(try selector(parsed, command: "notes"), in: corpus(parsed))
        if parsed.has("--json") {
            // Field-for-field copy of MCP `get_meeting_notes`.
            let value: MCPValue = [
                "meeting_id": .string(meeting.id.description),
                "title": .string(meeting.title),
                "notes": meeting.notesText.map { .string($0) } ?? .null,
                "generated_title": meeting.notes.map { .string($0.title) } ?? .null,
                "is_provisional": meeting.notes.map { .bool($0.isProvisional) } ?? .null,
                "generated_at": meeting.notes.map { .string($0.generatedAt.ISO8601Format()) } ?? .null,
            ]
            print(value.serialized(pretty: true))
            return
        }
        let title = meeting.notes.map(\.title).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty } ?? displayTitle(meeting.title)
        print("# \(title)")
        print("")
        guard let text = meeting.notesText else {
            print("no notes for this meeting\(meeting.notes?.isProvisional == true ? " yet (provisional title only)" : "")")
            return
        }
        if meeting.notes?.isProvisional == true { print("_Provisional notes: they are regenerated after the meeting is finalized._\n") }
        print(text)
    }

    // MARK: - search

    static let searchValueFlags: Set<String> = ["--meeting", "--limit", "--since", "--until", "--speaker"]

    /// Validates flags, resolves `--meeting <meeting>` to a full UUID, then runs `lvtool search`
    /// (meetings only unless `--include-history`).
    static func search(_ args: [String]) async throws -> Int32 {
        let parsed = try parse(args, valueFlags: searchValueFlags.union(["--tag"]), boolFlags: ["--include-history", "--no-history", "--no-fuzzy", "--json"])
        let text = parsed.positionals.joined(separator: " ")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CommandError.usage("`lvtool meetings search` needs a query")
        }
        let tag = try tagFilter(parsed)
        var values = parsed.values
        values.removeValue(forKey: "--tag")
        if let selector = values["--meeting"] {
            values["--meeting"] = try await resolve(selector, in: corpus(parsed)).description
        }
        var forwarded = values.map { "\($0.key)=\($0.value)" }
        if parsed.has("--json") { forwarded.append("--json") }
        if parsed.has("--no-fuzzy") { forwarded.append("--no-fuzzy") }
        if !parsed.has("--include-history") || parsed.has("--no-history") { forwarded.append("--no-history") }
        return await SearchCommand.run(forwarded, queryText: text, tag: tag)
    }

    // MARK: - Formatting helpers

    static func rounded(_ seconds: Double) -> Double {
        (seconds * 1000).rounded() / 1000
    }

    static func shortID(_ id: MeetingID) -> String {
        String(id.description.prefix(8)).lowercased()
    }

    static func displayTitle(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Untitled meeting" : trimmed
    }

    /// `yyyy-MM-dd HH:mm` in the local time zone.
    static func localDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}

extension String {
    fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}

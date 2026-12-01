import Foundation
import LVCore

// Read-only Model Context Protocol server logic (JSON-RPC 2.0). Behavioral port of Hex's
// `src/meeting/mcp.rs` (MIT, reference only), implemented independently.
//
// This type is transport-free: it maps one request line to at most one response line. The only
// transport is `lvtool mcp`, which pipes stdin/stdout through it. No sockets, no HTTP.
// It never writes to the corpus and never logs content.

// MARK: - JSON value

/// JSON value for MCP messages, with lossless integer handling (ids and numbers echo back unchanged).
public enum MCPValue: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([MCPValue])
    case object([String: MCPValue])

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int.self) { self = .int(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([MCPValue].self) { self = .array(v) }
        else if let v = try? c.decode([String: MCPValue].self) { self = .object(v) }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "unsupported JSON value") }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v.isFinite ? v : 0)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    public subscript(key: String) -> MCPValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    /// Integers, integral doubles and numeric strings.
    public var doubleValue: Double? {
        switch self {
        case .int(let v): return Double(v)
        case .double(let v): return v
        case .string(let s): return Double(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public static func parse(_ text: String) throws -> MCPValue {
        try JSONDecoder().decode(MCPValue.self, from: Data(text.utf8))
    }

    /// Compact single-line JSON (keys sorted for deterministic output).
    public func serialized(pretty: Bool = false) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted] : [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self), let text = String(data: data, encoding: .utf8) else { return "null" }
        return text
    }
}

extension MCPValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByFloatLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: MCPValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, MCPValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

// MARK: - Corpus

/// Read-only source of meetings (and optionally dictation history) for the MCP server.
public protocol MeetingCorpusProviding: Sendable {
    /// Every readable meeting. Order is not significant.
    func meetings() async throws -> [MeetingRecord]
    /// One meeting, or nil when it does not exist.
    func meeting(_ id: MeetingID) async throws -> MeetingRecord?
    func history() async throws -> [DictationEntry]
}

extension MeetingCorpusProviding {
    public func meeting(_ id: MeetingID) async throws -> MeetingRecord? {
        try await meetings().first { $0.id == id }
    }
    public func history() async throws -> [DictationEntry] { [] }
}

/// Fixed in-memory corpus (tests, previews).
public struct StaticMeetingCorpus: MeetingCorpusProviding {
    public let records: [MeetingRecord]
    public let entries: [DictationEntry]
    public init(meetings: [MeetingRecord], history: [DictationEntry] = []) {
        self.records = meetings
        self.entries = history
    }
    public func meetings() async throws -> [MeetingRecord] { records }
    public func history() async throws -> [DictationEntry] { entries }
}

// MARK: - Server

public struct MCPServer: Sendable {
    public static let latestProtocolVersion = "2025-06-18"
    public static let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
    public static let resourceScheme = "localvoice-meeting://"

    public enum ErrorCode {
        public static let parseError = -32700
        public static let invalidRequest = -32600
        public static let methodNotFound = -32601
        public static let invalidParams = -32602
        public static let internalError = -32603
        public static let resourceNotFound = -32002
    }

    public let corpus: any MeetingCorpusProviding
    public let serverName: String
    public let serverVersion: String
    let now: @Sendable () -> Date
    let calendar: Calendar

    public init(corpus: any MeetingCorpusProviding, serverName: String = "localvoice", serverVersion: String = "0.1.0", calendar: Calendar = .current, now: @escaping @Sendable () -> Date = { Date() }) {
        self.corpus = corpus
        self.serverName = serverName
        self.serverVersion = serverVersion
        self.calendar = calendar
        self.now = now
    }

    /// Handles one newline-delimited JSON-RPC message. Returns the response line, or nil for
    /// notifications (and blank input).
    public func handle(line: String) async -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let message: MCPValue
        do {
            message = try MCPValue.parse(trimmed)
        } catch {
            return Self.errorResponse(id: .null, code: ErrorCode.parseError, message: "Parse error").serialized()
        }
        return await handle(message)?.serialized()
    }

    /// Handles one decoded JSON-RPC message.
    public func handle(_ message: MCPValue) async -> MCPValue? {
        guard case .object(let object) = message else {
            // Batches were removed from MCP (2025-06-18); reject anything that is not one object.
            return Self.errorResponse(id: .null, code: ErrorCode.invalidRequest, message: "Invalid Request")
        }
        let id = object["id"]
        guard object["jsonrpc"] == "2.0", let method = object["method"]?.stringValue else {
            // A response sent by the client (to a request we never make): ignore it.
            if object["method"] == nil, object["result"] != nil || object["error"] != nil { return nil }
            return Self.errorResponse(id: id ?? .null, code: ErrorCode.invalidRequest, message: "Invalid Request")
        }
        let params = object["params"] ?? .object([:])
        guard let id else {
            // Notification (`notifications/initialized`, `notifications/cancelled`, ...): no reply.
            return nil
        }
        do {
            let result = try await dispatch(method: method, params: params)
            return ["jsonrpc": "2.0", "id": id, "result": result]
        } catch let error as RPCError {
            return Self.errorResponse(id: id, code: error.code, message: error.message)
        } catch {
            return Self.errorResponse(id: id, code: ErrorCode.internalError, message: "Internal error")
        }
    }

    struct RPCError: Error {
        let code: Int
        let message: String
    }

    /// A tool-level failure, reported inside a successful result with `isError: true`.
    struct ToolError: Error {
        let message: String
    }

    static func errorResponse(id: MCPValue, code: Int, message: String) -> MCPValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(message)]]
    }

    func dispatch(method: String, params: MCPValue) async throws -> MCPValue {
        switch method {
        case "initialize": return initialize(params)
        case "ping": return .object([:])
        case "tools/list": return ["tools": .array(Self.tools)]
        case "tools/call": return try await callTool(params)
        case "resources/list": return try await listResources()
        case "resources/templates/list":
            return ["resourceTemplates": [[
                "uriTemplate": .string(Self.resourceScheme + "{meeting_id}"),
                "name": "meeting",
                "description": "A recorded meeting: metadata, notes, chapters and transcript as Markdown.",
                "mimeType": "text/markdown",
            ]]]
        case "resources/read": return try await readResource(params)
        default: throw RPCError(code: ErrorCode.methodNotFound, message: "Method not found: \(method)")
        }
    }

    // MARK: initialize

    func initialize(_ params: MCPValue) -> MCPValue {
        let requested = params["protocolVersion"]?.stringValue
        let version = requested.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil } ?? Self.latestProtocolVersion
        return [
            "protocolVersion": .string(version),
            "capabilities": [
                "tools": ["listChanged": false],
                "resources": ["listChanged": false, "subscribe": false],
            ],
            "serverInfo": ["name": .string(serverName), "version": .string(serverVersion)],
            "instructions": "Read-only access to Local Voice meetings stored on this Mac. Use search_transcripts to find moments, then get_transcript for context. Times are seconds from the start of the meeting.",
        ]
    }

    // MARK: tools

    static let tools: [MCPValue] = {
        let readOnly: MCPValue = ["readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false]
        let dateHelp = "ISO-8601 date-time, YYYY-MM-DD, today, yesterday, or relative like 7d / 36h."
        func tool(_ name: String, _ description: String, _ properties: [String: MCPValue], required: [String] = []) -> MCPValue {
            [
                "name": .string(name),
                "description": .string(description),
                "inputSchema": [
                    "type": "object",
                    "properties": .object(properties),
                    "required": .array(required.map { .string($0) }),
                    "additionalProperties": false,
                ],
                "annotations": readOnly,
            ]
        }
        let meetingID: MCPValue = ["type": "string", "description": "Meeting UUID (from list_meetings or search_transcripts)."]
        return [
            tool("list_meetings", "List recorded meetings, newest first (or by relevance when `query` is given).", [
                "since": ["type": "string", "description": .string("Only meetings created at or after this time. " + dateHelp)],
                "until": ["type": "string", "description": .string("Only meetings created at or before this time. " + dateHelp)],
                "query": ["type": "string", "description": "Only meetings whose title, notes, chapters or transcript match."],
                "limit": ["type": "integer", "minimum": 1, "maximum": 200, "description": "Maximum results (default 20)."],
            ]),
            tool("search_transcripts", "Stemmed, typo-tolerant, BM25-ranked search over meeting titles, notes, chapters and transcript segments.", [
                "query": ["type": "string", "description": "Words to search for."],
                "meeting_id": meetingID,
                "since": ["type": "string", "description": .string(dateHelp)],
                "until": ["type": "string", "description": .string(dateHelp)],
                "speaker": ["type": "string", "description": "Only segments whose speaker label contains this text."],
                "include_history": ["type": "boolean", "description": "Also search dictation history (default false)."],
                "limit": ["type": "integer", "minimum": 1, "maximum": 100, "description": "Maximum hits (default 20)."],
            ], required: ["query"]),
            tool("get_transcript", "Transcript segments of one meeting, optionally limited to a time range or speaker.", [
                "meeting_id": meetingID,
                "start_seconds": ["type": "number", "minimum": 0, "description": "Only segments ending after this time."],
                "end_seconds": ["type": "number", "minimum": 0, "description": "Only segments starting before this time."],
                "speaker": ["type": "string", "description": "Only segments whose speaker label contains this text."],
            ], required: ["meeting_id"]),
            tool("get_meeting_notes", "Notes saved with one meeting (null when there are none).", ["meeting_id": meetingID], required: ["meeting_id"]),
            tool("get_chapters", "Chapters of one meeting with start times in seconds.", ["meeting_id": meetingID], required: ["meeting_id"]),
        ]
    }()

    static let toolNames: Set<String> = Set(tools.compactMap { $0["name"]?.stringValue })

    func callTool(_ params: MCPValue) async throws -> MCPValue {
        guard let name = params["name"]?.stringValue else {
            throw RPCError(code: ErrorCode.invalidParams, message: "Missing tool name")
        }
        let arguments = params["arguments"] ?? .object([:])
        guard case .object = arguments else {
            throw RPCError(code: ErrorCode.invalidParams, message: "Tool arguments must be an object")
        }
        guard Self.toolNames.contains(name) else {
            throw RPCError(code: ErrorCode.invalidParams, message: "Unknown tool: \(name)")
        }
        let output: MCPValue
        do {
            switch name {
            case "list_meetings": output = try await listMeetings(arguments)
            case "search_transcripts": output = try await searchTranscripts(arguments)
            case "get_transcript": output = try await getTranscript(arguments)
            case "get_meeting_notes": output = try await getNotes(arguments)
            case "get_chapters": output = try await getChapters(arguments)
            default: throw ToolError(message: "Unknown tool: \(name)")
            }
        } catch let error as ToolError {
            return ["content": [["type": "text", "text": .string(error.message)]], "isError": true]
        } catch {
            return ["content": [["type": "text", "text": "Could not read meeting data."]], "isError": true]
        }
        return [
            "content": [["type": "text", "text": .string(output.serialized(pretty: true))]],
            "structuredContent": output,
            "isError": false,
        ]
    }

    // MARK: argument helpers

    func optionalString(_ args: MCPValue, _ key: String) throws -> String? {
        guard let value = args[key], value != .null else { return nil }
        guard let s = value.stringValue else { throw ToolError(message: "`\(key)` must be a string") }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func optionalNumber(_ args: MCPValue, _ key: String) throws -> Double? {
        guard let value = args[key], value != .null else { return nil }
        guard let n = value.doubleValue, n.isFinite else { throw ToolError(message: "`\(key)` must be a number") }
        return n
    }

    func limit(_ args: MCPValue, default fallback: Int, max upper: Int) throws -> Int {
        guard let n = try optionalNumber(args, "limit") else { return fallback }
        guard n >= 1 else { throw ToolError(message: "`limit` must be at least 1") }
        return min(Int(n), upper)
    }

    func date(_ args: MCPValue, _ key: String, bound: SearchDateParser.Bound) throws -> Date? {
        guard let raw = try optionalString(args, key) else { return nil }
        guard let date = SearchDateParser.parse(raw, bound: bound, now: now(), calendar: calendar) else {
            throw ToolError(message: "`\(key)` is not a recognized date: use ISO-8601, YYYY-MM-DD, today, yesterday, or e.g. 7d / 36h")
        }
        return date
    }

    static func parseMeetingID(_ raw: String) -> MeetingID? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix(resourceScheme) { text = String(text.dropFirst(resourceScheme.count)) }
        return UUID(uuidString: text).map { MeetingID($0) }
    }

    func requiredMeeting(_ args: MCPValue) async throws -> MeetingRecord {
        guard let raw = try optionalString(args, "meeting_id") else { throw ToolError(message: "`meeting_id` is required") }
        guard let id = Self.parseMeetingID(raw) else { throw ToolError(message: "`meeting_id` must be a meeting UUID") }
        guard let meeting = try await corpus.meeting(id) else { throw ToolError(message: "No meeting with id \(id.description)") }
        return meeting
    }

    // MARK: tool implementations

    func listMeetings(_ args: MCPValue) async throws -> MCPValue {
        let since = try date(args, "since", bound: .lower)
        let until = try date(args, "until", bound: .upper)
        let query = try optionalString(args, "query")
        let limit = try limit(args, default: 20, max: 200)
        var meetings = try await corpus.meetings().filter { m in
            if let since, m.createdAt < since { return false }
            if let until, m.createdAt > until { return false }
            return true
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
        let page = meetings.prefix(limit).map(Self.summary)
        return ["meetings": .array(Array(page)), "count": .int(page.count), "total": .int(meetings.count)]
    }

    static func summary(_ m: MeetingRecord) -> MCPValue {
        [
            "meeting_id": .string(m.id.description),
            "uri": .string(resourceScheme + m.id.description),
            "title": .string(m.title),
            "created_at": .string(m.createdAt.ISO8601Format()),
            "ended_at": m.endedAt.map { .string($0.ISO8601Format()) } ?? .null,
            "duration_seconds": m.durationSeconds.map { .double(rounded($0)) } ?? .null,
            "segment_count": .int(m.segments.count),
            "speakers": .array(m.speakers.map { .string($0) }),
            "has_notes": .bool(m.notesText != nil),
            "chapter_count": .int(m.chapters.count),
        ]
    }

    func searchTranscripts(_ args: MCPValue) async throws -> MCPValue {
        guard let text = try optionalString(args, "query") else { throw ToolError(message: "`query` is required") }
        var meetingID: MeetingID?
        if let raw = try optionalString(args, "meeting_id") {
            guard let id = Self.parseMeetingID(raw) else { throw ToolError(message: "`meeting_id` must be a meeting UUID") }
            meetingID = id
        }
        let query = SearchQuery(text, meetingID: meetingID,
                                since: try date(args, "since", bound: .lower),
                                until: try date(args, "until", bound: .upper),
                                speaker: try optionalString(args, "speaker"),
                                limit: try limit(args, default: 20, max: 100))
        let includeHistory = args["include_history"]?.boolValue ?? false
        let meetings: [MeetingRecord]
        if let meetingID {
            meetings = try await corpus.meeting(meetingID).map { [$0] } ?? []
        } else {
            meetings = try await corpus.meetings()
        }
        let history = includeHistory && meetingID == nil ? try await corpus.history() : []
        let hits = TranscriptSearchIndex(meetings: meetings, history: history).search(query)
        return ["query": .string(text), "hits": .array(hits.map(Self.hitJSON)), "count": .int(hits.count)]
    }

    public static func hitJSON(_ hit: SearchHit) -> MCPValue {
        let d = hit.document
        return [
            "kind": .string(d.kind.rawValue),
            "meeting_id": d.meetingID.map { .string($0.description) } ?? .null,
            "meeting_title": d.meetingTitle.map { .string($0) } ?? .null,
            "entry_id": d.entryID.map { .string($0.uuidString) } ?? .null,
            "segment_id": d.segmentID.map { .string($0) } ?? .null,
            "start_seconds": d.start.map { .double(rounded($0)) } ?? .null,
            "end_seconds": d.end.map { .double(rounded($0)) } ?? .null,
            "timestamp": d.start.map { .string(timestamp($0)) } ?? .null,
            "date": .string(d.date.ISO8601Format()),
            "speaker": d.speaker.map { .string($0) } ?? .null,
            "snippet": .string(hit.snippet),
            "score": .double((hit.score * 1000).rounded() / 1000),
        ]
    }

    func getTranscript(_ args: MCPValue) async throws -> MCPValue {
        let meeting = try await requiredMeeting(args)
        let start = try optionalNumber(args, "start_seconds")
        let end = try optionalNumber(args, "end_seconds")
        if let start, let end, end < start { throw ToolError(message: "`end_seconds` must not be before `start_seconds`") }
        let speaker = try optionalString(args, "speaker").map(TextNormalizer.fold)
        let segments = meeting.segments.filter { s in
            if let start, s.end <= start { return false }
            if let end, s.start >= end { return false }
            if let speaker, !TextNormalizer.fold(s.speaker).contains(speaker) { return false }
            return true
        }.sorted { $0.start < $1.start }
        return [
            "meeting_id": .string(meeting.id.description),
            "title": .string(meeting.title),
            "segments": .array(segments.map { s in
                [
                    "segment_id": .string(s.id),
                    "start_seconds": .double(Self.rounded(s.start)),
                    "end_seconds": .double(Self.rounded(s.end)),
                    "timestamp": .string(Self.timestamp(s.start)),
                    "speaker": .string(s.speaker),
                    "source": .string(s.source),
                    "text": .string(s.text),
                ]
            }),
            "count": .int(segments.count),
        ]
    }

    func getNotes(_ args: MCPValue) async throws -> MCPValue {
        let meeting = try await requiredMeeting(args)
        return [
            "meeting_id": .string(meeting.id.description),
            "title": .string(meeting.title),
            "notes": meeting.notesText.map { .string($0) } ?? .null,
            "generated_title": meeting.notes.map { .string($0.title) } ?? .null,
            "is_provisional": meeting.notes.map { .bool($0.isProvisional) } ?? .null,
            "generated_at": meeting.notes.map { .string($0.generatedAt.ISO8601Format()) } ?? .null,
        ]
    }

    func getChapters(_ args: MCPValue) async throws -> MCPValue {
        let meeting = try await requiredMeeting(args)
        return [
            "meeting_id": .string(meeting.id.description),
            "title": .string(meeting.title),
            "chapters": .array(meeting.chapters.map { c in
                [
                    "id": .string(c.id),
                    "title": .string(c.title),
                    "start_seconds": .double(Self.rounded(c.startSeconds)),
                    "end_seconds": .double(Self.rounded(c.endSeconds)),
                    "timestamp": .string(Self.timestamp(c.startSeconds)),
                    "summary": c.summary.map { .string($0) } ?? .null,
                ]
            }),
            "count": .int(meeting.chapters.count),
        ]
    }

    // MARK: resources

    func listResources() async throws -> MCPValue {
        let meetings = try await corpus.meetings().sorted { $0.createdAt > $1.createdAt }
        return ["resources": .array(meetings.map { m in
            [
                "uri": .string(Self.resourceScheme + m.id.description),
                "name": .string(m.title.isEmpty ? m.id.description : m.title),
                "description": .string("Meeting on \(m.createdAt.ISO8601Format()) with \(m.segments.count) transcript segments"),
                "mimeType": "text/markdown",
            ]
        })]
    }

    func readResource(_ params: MCPValue) async throws -> MCPValue {
        guard let uri = params["uri"]?.stringValue else {
            throw RPCError(code: ErrorCode.invalidParams, message: "Missing resource uri")
        }
        guard uri.lowercased().hasPrefix(Self.resourceScheme), let id = Self.parseMeetingID(uri),
              let meeting = try await corpus.meeting(id) else {
            throw RPCError(code: ErrorCode.resourceNotFound, message: "Resource not found: \(uri)")
        }
        return ["contents": [["uri": .string(uri), "mimeType": "text/markdown", "text": .string(Self.markdown(meeting))]]]
    }

    /// Meeting metadata, notes, chapters and transcript as Markdown.
    public static func markdown(_ m: MeetingRecord) -> String {
        var lines: [String] = ["# \(m.title.isEmpty ? "Untitled meeting" : m.title)", ""]
        lines.append("- Meeting ID: \(m.id.description)")
        lines.append("- Started: \(m.createdAt.ISO8601Format())")
        if let ended = m.endedAt { lines.append("- Ended: \(ended.ISO8601Format())") }
        if let duration = m.durationSeconds { lines.append("- Duration: \(timestamp(duration))") }
        let speakers = m.speakers
        if !speakers.isEmpty { lines.append("- Speakers: \(speakers.joined(separator: ", "))") }
        if let notes = m.notesText {
            lines += ["", "## Notes", "", notes]
        }
        if !m.chapters.isEmpty {
            lines += ["", "## Chapters", ""]
            for c in m.chapters {
                var line = "- [\(timestamp(c.startSeconds))] \(c.title)"
                if let summary = c.summary, !summary.isEmpty { line += " — \(summary)" }
                lines.append(line)
            }
        }
        lines += ["", "## Transcript", ""]
        if m.segments.isEmpty {
            lines.append("_No transcript yet._")
        } else {
            for s in m.segments.sorted(by: { $0.start < $1.start }) {
                lines.append("**[\(timestamp(s.start))] \(s.speaker):** \(s.text)")
                lines.append("")
            }
            if lines.last == "" { lines.removeLast() }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: formatting

    /// `HH:MM:SS` for a non-negative number of seconds.
    public static func timestamp(_ seconds: Double) -> String {
        let total = Int(max(0, seconds.isFinite ? seconds : 0).rounded(.down))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    static func rounded(_ seconds: Double) -> Double {
        (seconds * 1000).rounded() / 1000
    }
}

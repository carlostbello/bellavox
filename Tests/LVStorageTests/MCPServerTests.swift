import Foundation
import LVCore
@testable import LVStorage
import Testing

@Suite("MCP server: JSON-RPC handling")
struct MCPServerTests {
    typealias F = SearchFixtures

    func makeServer(history: [DictationEntry] = [F.historyEntry]) -> MCPServer {
        MCPServer(corpus: StaticMeetingCorpus(meetings: F.meetings, history: history), serverVersion: "9.9.9",
                  calendar: F.utc, now: { F.fixtureNow })
    }

    func request(_ method: String, id: MCPValue = 1, params: MCPValue? = nil) -> MCPValue {
        var object: [String: MCPValue] = ["jsonrpc": "2.0", "id": id, "method": .string(method)]
        if let params { object["params"] = params }
        return .object(object)
    }

    /// Result of a successful request (fails the test on an error response).
    func result(_ server: MCPServer, _ method: String, _ params: MCPValue? = nil) async throws -> MCPValue {
        let response = try #require(await server.handle(request(method, params: params)))
        #expect(response["error"] == nil)
        return try #require(response["result"])
    }

    /// `structuredContent` of a successful tool call.
    func tool(_ server: MCPServer, _ name: String, _ arguments: MCPValue = [:]) async throws -> MCPValue {
        let r = try await result(server, "tools/call", ["name": .string(name), "arguments": arguments])
        #expect(r["isError"] == false)
        return try #require(r["structuredContent"])
    }

    /// Error text of a tool call that reported `isError: true`.
    func toolError(_ server: MCPServer, _ name: String, _ arguments: MCPValue) async throws -> String {
        let r = try await result(server, "tools/call", ["name": .string(name), "arguments": arguments])
        #expect(r["isError"] == true)
        guard case .array(let content)? = r["content"] else { return "" }
        return content.first?["text"]?.stringValue ?? ""
    }

    func errorCode(_ response: MCPValue?) -> Int? {
        if case .int(let code)? = response?["error"]?["code"] { return code }
        return nil
    }

    func array(_ value: MCPValue?) -> [MCPValue] {
        if case .array(let a)? = value { return a }
        return []
    }

    // MARK: lifecycle

    @Test func initializeNegotiatesProtocolVersion() async throws {
        let server = makeServer()
        let r = try await result(server, "initialize", ["protocolVersion": "2025-03-26", "capabilities": [:], "clientInfo": ["name": "t", "version": "1"]])
        #expect(r["protocolVersion"] == "2025-03-26")
        #expect(r["serverInfo"]?["name"] == "localvoice")
        #expect(r["serverInfo"]?["version"] == "9.9.9")
        #expect(r["capabilities"]?["tools"] != nil)
        #expect(r["capabilities"]?["resources"] != nil)

        let unknown = try await result(server, "initialize", ["protocolVersion": "1999-01-01"])
        #expect(unknown["protocolVersion"] == .string(MCPServer.latestProtocolVersion))
    }

    @Test func notificationsGetNoResponse() async {
        let server = makeServer()
        #expect(await server.handle(["jsonrpc": "2.0", "method": "notifications/initialized"]) == nil)
        #expect(await server.handle(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 3]]) == nil)
        #expect(await server.handle(line: "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}") == nil)
        #expect(await server.handle(line: "   ") == nil)
        // A client response to a request we never sent is ignored.
        #expect(await server.handle(["jsonrpc": "2.0", "id": 7, "result": [:]]) == nil)
    }

    @Test func pingReturnsEmptyResult() async throws {
        #expect(try await result(makeServer(), "ping") == [:])
    }

    @Test func protocolErrors() async {
        let server = makeServer()
        let parse = await server.handle(line: "{not json")
        let parsed = try? MCPValue.parse(parse ?? "")
        #expect(errorCode(parsed) == MCPServer.ErrorCode.parseError)
        #expect(parsed?["id"] == .null)

        #expect(errorCode(await server.handle(request("does/not/exist"))) == MCPServer.ErrorCode.methodNotFound)
        #expect(errorCode(await server.handle(["id": 1, "method": "ping"])) == MCPServer.ErrorCode.invalidRequest)
        #expect(errorCode(await server.handle([["jsonrpc": "2.0", "id": 1, "method": "ping"]])) == MCPServer.ErrorCode.invalidRequest)
        #expect(errorCode(await server.handle(request("tools/call", params: ["name": "delete_everything"]))) == MCPServer.ErrorCode.invalidParams)
        #expect(errorCode(await server.handle(request("tools/call", params: [:]))) == MCPServer.ErrorCode.invalidParams)
        #expect(errorCode(await server.handle(request("tools/call", params: ["name": "list_meetings", "arguments": [1]]))) == MCPServer.ErrorCode.invalidParams)
    }

    @Test func lineTransportPreservesIDsAndEmitsOneLine() async throws {
        let server = makeServer()
        let line = try #require(await server.handle(line: #"{"jsonrpc":"2.0","id":"abc-1","method":"tools/list"}"#))
        #expect(!line.contains("\n"))
        let response = try MCPValue.parse(line)
        #expect(response["id"] == "abc-1")
        #expect(response["jsonrpc"] == "2.0")

        let numeric = try MCPValue.parse(try #require(await server.handle(line: #"{"jsonrpc":"2.0","id":42,"method":"ping"}"#)))
        #expect(numeric["id"] == 42)
    }

    // MARK: tools

    @Test func toolsListExposesReadOnlyTools() async throws {
        let tools = array(try await result(makeServer(), "tools/list")["tools"])
        let names = tools.compactMap { $0["name"]?.stringValue }
        #expect(names == ["list_meeting_tags", "list_meetings", "search_transcripts", "get_transcript", "get_meeting_notes", "get_chapters"])
        for t in tools {
            #expect(t["annotations"]?["readOnlyHint"] == true)
            #expect(t["inputSchema"]?["type"] == "object")
        }
    }

    @Test func tagQueriesUseHeaderLabelsAndRestrictSearch() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        func record(_ title: String, day: Double, tags: [String]?) async throws -> MeetingRecord {
            let header = MeetingHeader(title: title, createdAt: Date(timeIntervalSince1970: day * 86_400),
                                       origin: HostTime(nanos: 0), sources: [.microphone], tags: tags)
            try await store.create(header)
            return MeetingRecord(document: try await store.loadDocument(header.id), segments: [])
        }
        let older = try await record("Budget plan", day: 1, tags: ["Team Blue", "team blue", "Zulu"])
        let newer = try await record("Budget review", day: 2, tags: ["team blue", "Alpha"])
        let legacy = try await record("Budget summary", day: 3, tags: nil)
        let server = MCPServer(corpus: StaticMeetingCorpus(meetings: [older, legacy, newer], history: [F.historyEntry]),
                               calendar: F.utc)

        let catalog = try await tool(server, "list_meeting_tags")
        #expect(catalog["tags"] == [
            ["name": "Alpha", "meetings": 1],
            ["name": "team blue", "meetings": 2],
            ["name": "Zulu", "meetings": 1],
        ])
        let prefixed = try await tool(server, "list_meeting_tags", ["prefix": " TEAM "])
        #expect(prefixed["tags"] == [["name": "team blue", "meetings": 2]])
        #expect(try await tool(server, "list_meeting_tags", ["prefix": "missing"])["tags"] == [])

        let all = try await tool(server, "list_meetings")
        #expect(array(all["meetings"]).first?["tags"] == [])
        let listed = try await tool(server, "list_meetings", ["tag": " TEAM   BLUE ", "query": "budget", "limit": 1])
        #expect(listed["total"] == 2)
        #expect(listed["count"] == 1)
        let dated = try await tool(server, "list_meetings", ["tag": "team blue", "since": "1970-01-03"])
        #expect(array(dated["meetings"]).first?["meeting_id"] == .string(newer.id.description))
        #expect(dated["total"] == 1)
        #expect(try await tool(server, "list_meetings", ["tag": "team"])["count"] == 0)

        let hits = try await tool(server, "search_transcripts", ["query": "budget", "tag": "zulu"])
        #expect(array(hits["hits"]).map { $0["meeting_id"] } == [.string(older.id.description)])
        let excluded = try await tool(server, "search_transcripts", [
            "query": "budget", "tag": "zulu", "meeting_id": .string(newer.id.description),
        ])
        #expect(excluded["hits"] == [])
        #expect(try await tool(server, "search_transcripts", ["query": "zulu", "tag": "zulu"])["hits"] == [])
        let unrestricted = try await tool(server, "search_transcripts", ["query": "spreadsheet", "include_history": true])
        #expect(array(unrestricted["hits"]).contains { $0["entry_id"] != .null })
        let restricted = try await tool(server, "search_transcripts", [
            "query": "spreadsheet", "tag": "zulu", "include_history": true,
        ])
        #expect(restricted["hits"] == [])

        #expect(try await toolError(server, "list_meetings", ["tag": "   "]).contains("must not be empty"))
        #expect(try await toolError(server, "search_transcripts", ["query": "budget", "tag": 1]).contains("must be a string"))
        #expect(try await toolError(server, "list_meeting_tags", ["prefix": true]).contains("must be a string"))
    }

    @Test func listMeetingsFiltersSortsAndLimits() async throws {
        let server = makeServer()
        let all = try await tool(server, "list_meetings")
        #expect(array(all["meetings"]).compactMap { $0["meeting_id"]?.stringValue } == [F.designID.description, F.budgetID.description])
        #expect(all["count"] == 2)
        let budget = array(all["meetings"])[1]
        #expect(budget["title"] == "Quarterly budget review")
        #expect(budget["duration_seconds"] == .double(3600))
        #expect(budget["speakers"] == ["Ana", "Speaker 2"])
        #expect(budget["has_notes"] == true)
        #expect(budget["chapter_count"] == 2)
        #expect(budget["uri"] == .string("localvoice-meeting://" + F.budgetID.description))

        let limited = try await tool(server, "list_meetings", ["limit": 1])
        #expect(limited["count"] == 1)
        #expect(limited["total"] == 2)

        let recent = try await tool(server, "list_meetings", ["since": "yesterday"])
        #expect(array(recent["meetings"]).compactMap { $0["meeting_id"]?.stringValue } == [F.designID.description])
        let older = try await tool(server, "list_meetings", ["until": "2026-11-29"])
        #expect(array(older["meetings"]).compactMap { $0["meeting_id"]?.stringValue } == [F.budgetID.description])

        let byQuery = try await tool(server, "list_meetings", ["query": "kubernetes"])
        #expect(array(byQuery["meetings"]).compactMap { $0["meeting_id"]?.stringValue } == [F.budgetID.description])

        let message = try await toolError(server, "list_meetings", ["since": "next week"])
        #expect(message.contains("since"))
        _ = try await toolError(server, "list_meetings", ["limit": 0])
    }

    @Test func quotedSearchAndFuzzyControl() async throws {
        let server = makeServer()
        let exact = try await tool(server, "search_transcripts", ["query": #""kubernetes migration""#, "fuzzy": false])
        #expect(!array(exact["hits"]).isEmpty)
        let reversed = try await tool(server, "search_transcripts", ["query": #""migration kubernetes""#])
        #expect(array(reversed["hits"]).isEmpty)
        let miss = try await tool(server, "search_transcripts", ["query": "kubernetez", "fuzzy": false])
        #expect(array(miss["hits"]).isEmpty)
        _ = try await toolError(server, "search_transcripts", ["query": "hello", "fuzzy": "no"])
    }

    @Test func searchTranscriptsReturnsRankedHits() async throws {
        let server = makeServer()
        let r = try await tool(server, "search_transcripts", ["query": "kubernetes migration"])
        let hits = array(r["hits"])
        let top = try #require(hits.first)
        #expect(top["meeting_id"] == .string(F.budgetID.description))
        #expect(top["kind"] == "segment")
        #expect(top["segment_id"] == "microphone-192000")
        #expect(top["start_seconds"] == .double(12))
        #expect(top["timestamp"] == "00:00:12")
        #expect(top["speaker"] == "Ana")
        #expect(top["snippet"] == "Let's discuss hiring for the kubernetes migration.")
        if case .double(let score)? = top["score"] { #expect(score > 0) } else { Issue.record("score missing") }

        // Fuzzy + stemmed, scoped to one meeting.
        let scoped = try await tool(server, "search_transcripts", ["query": "budgets", "meeting_id": .string(F.designID.description)])
        let scopedHits = array(scoped["hits"])
        #expect(!scopedHits.isEmpty)
        #expect(scopedHits.allSatisfy { $0["meeting_id"] == .string(F.designID.description) })

        // History is opt-in.
        let withoutHistory = array(try await tool(server, "search_transcripts", ["query": "spreadsheet"])["hits"])
        #expect(withoutHistory.allSatisfy { $0["kind"] != "dictation" })
        let withHistory = array(try await tool(server, "search_transcripts", ["query": "spreadsheet", "include_history": true])["hits"])
        #expect(withHistory.contains { $0["kind"] == "dictation" && $0["entry_id"] == .string(F.historyID.uuidString) })

        let dated = array(try await tool(server, "search_transcripts", ["query": "budget", "since": "2026-11-30", "until": "today"])["hits"])
        #expect(!dated.isEmpty && dated.allSatisfy { $0["meeting_id"] == .string(F.designID.description) })

        #expect(try await tool(server, "search_transcripts", ["query": "budget", "limit": 1])["count"] == 1)

        _ = try await toolError(server, "search_transcripts", [:])
        _ = try await toolError(server, "search_transcripts", ["query": "x", "meeting_id": "not-a-uuid"])
        _ = try await toolError(server, "search_transcripts", ["query": 5])
    }

    @Test func getTranscriptFiltersByTimeAndSpeaker() async throws {
        let server = makeServer()
        let id = MCPValue.string(F.budgetID.description)
        let all = try await tool(server, "get_transcript", ["meeting_id": id])
        #expect(all["count"] == 3)
        #expect(all["title"] == "Quarterly budget review")
        let first = array(all["segments"]).first
        #expect(first?["text"] == "Welcome everyone to the quarterly review.")
        #expect(first?["source"] == "microphone")

        let windowed = try await tool(server, "get_transcript", ["meeting_id": id, "start_seconds": 5, "end_seconds": 12.5])
        #expect(array(windowed["segments"]).compactMap { $0["segment_id"]?.stringValue } == ["systemAudio-80000", "microphone-192000"])

        let ana = try await tool(server, "get_transcript", ["meeting_id": .string("localvoice-meeting://" + F.budgetID.description.lowercased()), "speaker": "ANA"])
        #expect(ana["count"] == 2)

        let missing = try await toolError(server, "get_transcript", ["meeting_id": .string(UUID().uuidString)])
        #expect(missing.contains("No meeting"))
        _ = try await toolError(server, "get_transcript", [:])
        _ = try await toolError(server, "get_transcript", ["meeting_id": id, "start_seconds": 10, "end_seconds": 5])
        _ = try await toolError(server, "get_transcript", ["meeting_id": id, "start_seconds": "soon"])
    }

    @Test func notesAndChapters() async throws {
        let server = makeServer()
        let notes = try await tool(server, "get_meeting_notes", ["meeting_id": .string(F.budgetID.description)])
        #expect(notes["notes"] == "Action items: finalize the marketing spreadsheet.")
        #expect(notes["generated_title"] == "Quarterly budget review")
        #expect(notes["is_provisional"] == false)
        let none = try await tool(server, "get_meeting_notes", ["meeting_id": .string(F.designID.description)])
        #expect(none["notes"] == .null)

        let chapters = try await tool(server, "get_chapters", ["meeting_id": .string(F.budgetID.description)])
        let list = array(chapters["chapters"])
        #expect(list.compactMap { $0["title"]?.stringValue } == ["Introductions", "Hiring"])
        #expect(list[1]["timestamp"] == "00:10:00")
        #expect(list[1]["summary"] == "Discussed hiring two engineers")
        #expect(list[0]["summary"] == .null)
        #expect(list[1]["id"] == .string(MeetingChapter.stableID(startSeconds: 600)))
        #expect(list[0]["end_seconds"] == .double(600))
    }

    @Test func toolResultCarriesTextContent() async throws {
        let r = try await result(makeServer(), "tools/call", ["name": "get_meeting_notes", "arguments": ["meeting_id": .string(F.designID.description)]])
        let text = array(r["content"]).first?["text"]?.stringValue ?? ""
        #expect(try MCPValue.parse(text) == r["structuredContent"])
    }

    // MARK: resources

    @Test func resourcesListAndRead() async throws {
        let server = makeServer()
        let resources = array(try await result(server, "resources/list")["resources"])
        #expect(resources.compactMap { $0["uri"]?.stringValue } == ["localvoice-meeting://" + F.designID.description, "localvoice-meeting://" + F.budgetID.description])
        #expect(resources.allSatisfy { $0["mimeType"] == "text/markdown" })

        let uri = "localvoice-meeting://" + F.budgetID.description
        let contents = array(try await result(server, "resources/read", ["uri": .string(uri)])["contents"])
        let markdown = try #require(contents.first?["text"]?.stringValue)
        #expect(contents.first?["uri"] == .string(uri))
        #expect(markdown.hasPrefix("# Quarterly budget review\n"))
        #expect(markdown.contains("- Meeting ID: \(F.budgetID.description)"))
        #expect(markdown.contains("- Duration: 01:00:00"))
        #expect(markdown.contains("## Notes\n\nAction items: finalize the marketing spreadsheet."))
        #expect(markdown.contains("- [00:10:00] Hiring — Discussed hiring two engineers"))
        #expect(markdown.contains("**[00:00:12] Ana:** Let's discuss hiring for the kubernetes migration."))

        let templates = array(try await result(server, "resources/templates/list")["resourceTemplates"])
        #expect(templates.first?["uriTemplate"] == "localvoice-meeting://{meeting_id}")

        let notFound = await server.handle(request("resources/read", params: ["uri": .string("localvoice-meeting://" + UUID().uuidString)]))
        #expect(errorCode(notFound) == MCPServer.ErrorCode.resourceNotFound)
        let wrongScheme = await server.handle(request("resources/read", params: ["uri": "file:///etc/passwd"]))
        #expect(errorCode(wrongScheme) == MCPServer.ErrorCode.resourceNotFound)
        #expect(errorCode(await server.handle(request("resources/read", params: [:]))) == MCPServer.ErrorCode.invalidParams)
    }

    @Test func markdownForEmptyMeeting() {
        let m = MeetingRecord(id: F.designID, title: "", createdAt: F.fixtureNow)
        let md = MCPServer.markdown(m)
        #expect(md.hasPrefix("# Untitled meeting\n"))
        #expect(md.contains("_No transcript yet._"))
    }

    @Test func timestampFormatting() {
        #expect(MCPServer.timestamp(0) == "00:00:00")
        #expect(MCPServer.timestamp(3725.9) == "01:02:05")
        #expect(MCPServer.timestamp(-4) == "00:00:00")
        #expect(MCPServer.timestamp(.nan) == "00:00:00")
    }

    @Test func valueRoundTripKeepsIntegersAndDoubles() throws {
        let v = try MCPValue.parse(#"{"a":1,"b":1.5,"c":[true,null,"x"],"d":{"e":-2}}"#)
        #expect(v["a"] == 1)
        #expect(v["b"] == 1.5)
        #expect(v["c"] == [true, .null, "x"])
        #expect(v["d"]?["e"] == -2)
        #expect(try MCPValue.parse(v.serialized()) == v)
        #expect(v.serialized() == #"{"a":1,"b":1.5,"c":[true,null,"x"],"d":{"e":-2}}"#)
    }
}

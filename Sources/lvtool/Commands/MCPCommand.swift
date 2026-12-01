// `lvtool mcp`: read-only Model Context Protocol server over stdio.
//
// Transport is newline-delimited JSON-RPC 2.0 on stdin/stdout ONLY: no sockets, no HTTP, no
// network APIs. stdout carries protocol messages exclusively; diagnostics go to stderr and
// never include meeting content.

import Foundation
import LVStorage

enum MCPCommand {
    static let help = """
    usage: lvtool mcp [--root <dir>]

    Serves Local Voice meetings to an MCP client over stdin/stdout (read-only).
    Tools: list_meetings, search_transcripts, get_transcript, get_meeting_notes, get_chapters.
    Resources: localvoice-meeting://<meeting_id> (Markdown).

    Example client configuration:
      { "command": "/path/to/lvtool", "args": ["mcp"] }

    --root <dir>   data root (default $LV_DATA_DIR, else ~/Library/Application Support/LocalVoice)
    """

    static func run(_ args: [String]) async -> Int32 {
        if hasFlag(args, "--help") || hasFlag(args, "-h") {
            print(help)
            return 0
        }
        let server = MCPServer(corpus: StorageCorpus(paths: resolveAppPaths(args)), serverName: "localvoice", serverVersion: "0.1.0")
        let stdout = FileHandle.standardOutput
        while let line = readLine(strippingNewline: true) {
            guard let response = await server.handle(line: line) else { continue }
            stdout.write(Data((response + "\n").utf8))
        }
        return 0
    }
}

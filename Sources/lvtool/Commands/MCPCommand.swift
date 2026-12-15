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

    Serves BellaVox meetings to an MCP client over stdin/stdout (read-only).
    Tools: list_meeting_tags, list_meetings, search_transcripts, get_transcript,
           get_meeting_notes, get_chapters.
    Resources: localvoice-meeting://<meeting_id> (Markdown).

    Meetings that are recording right now are listed with in_progress: true and serve a
    provisional live draft. get_transcript returns next_cursor: pass it back as `cursor` to read
    only newer speech; cursor_reset: true (e.g. "finalized" after Stop) means replace what you hold.
    stdout carries JSON-RPC messages only; nothing under the data root is ever written.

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
        // stdout is reserved for protocol messages: one compact JSON-RPC response per line,
        // written unbuffered so the client sees each reply immediately. Nothing else is printed.
        let stdout = FileHandle.standardOutput
        while let line = readLine(strippingNewline: true) {
            guard let response = await server.handle(line: line) else { continue }
            stdout.write(Data((response + "\n").utf8))
        }
        return 0
    }
}

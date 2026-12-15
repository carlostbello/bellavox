// lvtool: headless CLI. Bundled as BellaVox.app/Contents/MacOS/lvtool, where it serves as the
// read-only stdio MCP server (`lvtool mcp`), read-only meetings/search/history CLI, and opt-in
// desktop control client. The asset, transcription and benchmark commands are
// developer verification tools.
// Exit codes (docs/implementation-plan.md §7): 0 pass, 2 assertion failed, 3 model missing,
// 4 hash/size mismatch, 5 unexpected file, 6 model failed to load, 64 usage.
//
// Each subcommand receives the arguments AFTER its own name, e.g. for
// `lvtool transcribe a.wav --json`, `TranscribeCommand.run(["a.wav", "--json"])`.

import Foundation

let usageText = """
usage: lvtool <command> [options]

commands:
  assets list   [--manifest <path>]
  assets verify [--kind asr|diarizer] [--manifest <path>]
  assets status [--manifest <path>]
  assets download [--kind asr|diarizer|all] [--into <root>] [--manifest <path>]
  assets import <folder> --kind asr|diarizer [--into <root>] [--manifest <path>]
  transcribe    <audio> [options]      (see `lvtool transcribe --help`)
  diarize       <audio> [options]      (see `lvtool diarize --help`)
  bench         [options]              (see `lvtool bench --help`)
  search        <query> [options]      (see `lvtool search --help`)
  meetings      list|tags|show|chapters|notes|search   read-only meetings CLI (see `lvtool meetings --help`)
  history       [list|stats]          read-only dictation history (see `lvtool history --help`)
  settings      list|get              inspect saved preferences
  vocabulary    list|check            export entries or check a CSV file
  process       [--app <id>] [--domain <host>]    apply local output rules on stdin
  control       status|watch|open           opt-in desktop control (see `lvtool control --help`)
  mcp           [--root <dir>]         read-only MCP server on stdin/stdout (see `lvtool mcp --help`)

environment:
  LV_MODELS_DIR  model root searched first (then ~/Library/Application Support/LocalVoice/Models)
  HF_ENDPOINT    optional HTTPS mirror for model downloads
  LV_MANIFEST    manifest path when --manifest is not given (default ./Support/ModelManifest.json)
  LV_DATA_DIR    data root for search / meetings / history / preferences / process / mcp (default ~/Library/Application Support/LocalVoice)

exit codes: 0 pass, 2 assertion failed, 3 model missing, 4 hash/size mismatch,
            5 unexpected file, 6 model failed to load (search / meetings / history: data unreadable),
            64 usage (meetings: also unknown, ambiguous or invalid meeting selector)
"""

let commandLineArguments = Array(ProcessInfo.processInfo.arguments.dropFirst())
let subcommandArguments = Array(commandLineArguments.dropFirst())
let exitStatus: Int32

switch commandLineArguments.first {
case "assets":
    exitStatus = await AssetsCommand.run(subcommandArguments)
case "transcribe":
    exitStatus = await TranscribeCommand.run(subcommandArguments)
case "bench":
    exitStatus = await BenchCommand.run(subcommandArguments)
case "diarize":
    exitStatus = await DiarizeCommand.run(subcommandArguments)
case "search":
    exitStatus = await SearchCommand.run(subcommandArguments)
case "meetings":
    exitStatus = await MeetingsCommand.run(subcommandArguments)
case "history":
    exitStatus = await HistoryCommand.run(subcommandArguments)
case let command? where command == "settings" || command == "vocabulary" || command == "process":
    exitStatus = PreferencesCommand.run(command, subcommandArguments)
case "control":
    exitStatus = await ControlCommand.run(subcommandArguments)
case "mcp":
    exitStatus = await MCPCommand.run(subcommandArguments)
case "help", "-h", "--help":
    print(usageText)
    exitStatus = 0
default:
    printError(usageText)
    exitStatus = 64
}

exit(exitStatus)

// lvtool: headless verification CLI. Never shipped inside LocalVoice.app.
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
  assets import <folder> --kind asr|diarizer [--into <root>] [--manifest <path>]
  transcribe    <audio> [options]      (see `lvtool transcribe --help`)
  diarize       <audio> [options]      (see `lvtool diarize --help`)
  bench         [options]              (see `lvtool bench --help`)
  search        <query> [options]      (see `lvtool search --help`)
  mcp           [--root <dir>]         read-only MCP server on stdin/stdout (see `lvtool mcp --help`)

environment:
  LV_MODELS_DIR  model root searched first (then ~/Library/Application Support/LocalVoice/Models)
  LV_MANIFEST    manifest path when --manifest is not given (default ./Support/ModelManifest.json)
  LV_DATA_DIR    data root for search / mcp (default ~/Library/Application Support/LocalVoice)

exit codes: 0 pass, 2 assertion failed, 3 model missing, 4 hash/size mismatch,
            5 unexpected file, 6 model failed to load, 64 usage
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

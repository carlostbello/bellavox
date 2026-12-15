import Foundation
import LVCore
import LVStorage
import LVText

/// Inspect persisted preferences offline. Never expose file paths, microphone identifiers,
/// app rules or user-authored text in the general settings response.
enum PreferencesCommand {
    static let help = """
    usage: lvtool settings list|get <key> [--root <dir>]
           lvtool vocabulary list [--csv] [--root <dir>]
           lvtool vocabulary check <file.csv>
           lvtool process [--app <bundle-id>] [--domain <host>] [--root <dir>]
    process reads up to 256 KiB UTF-8 from stdin and prints plain text. No AI or clipboard.
    Read-only. Output is JSON unless --csv is supplied. Missing files use app defaults.
    """

    static func run(_ command: String, _ arguments: [String]) -> Int32 {
        if arguments == ["--help"] || arguments == ["-h"] { print(help); return 0 }
        var args = arguments
        var paths = resolveAppPaths([])
        if let index = args.firstIndex(of: "--root") {
            guard index + 1 < args.count, !args[index + 1].isEmpty, !args[index + 1].hasPrefix("--") else {
                printError(help); return 64
            }
            paths = resolveAppPaths(["--root", args[index + 1]])
            args.removeSubrange(index...index + 1)
        }
        do {
            if command == "process" {
                var options: [String: String] = [:]
                while !args.isEmpty {
                    guard args.count >= 2, ["--app", "--domain"].contains(args[0]),
                          !args[1].hasPrefix("--"), !args[1].isEmpty, options[args[0]] == nil else {
                        printError(help); return 64
                    }
                    options[args[0]] = args[1]
                    args.removeFirst(2)
                }
                let limit = 256 * 1024
                var data = Data()
                while data.count <= limit, let bytes = try FileHandle.standardInput.read(upToCount: limit + 1 - data.count), !bytes.isEmpty {
                    data.append(bytes)
                }
                guard data.count <= limit, let raw = String(data: data, encoding: .utf8) else {
                    printError("Expected up to 256 KiB of UTF-8"); return 64
                }
                let context = RuleContext(dictionary: try dictionary(paths), targetBundleID: options["--app"],
                                          targetDomain: options["--domain"], output: try preferences(paths).output)
                print(DictationPipeline().process(raw, context: context))
                return 0
            }
            if command == "vocabulary" {
                if args.count == 2, args[0] == "check", !args[1].hasPrefix("--") {
                    let text = try String(contentsOfFile: args[1], encoding: .utf8)
                    let parsed = try VocabularyCSV.parseEntries(text)
                    try output(["entries": parsed.entries.count, "skippedRows": parsed.skippedRows] as [String: Any])
                    return parsed.skippedRows.isEmpty ? 0 : 2
                }
                guard args == ["list"] || args == ["list", "--csv"] else { printError(help); return 64 }
                let entries = try dictionary(paths)
                if args.contains("--csv") { print(VocabularyCSV.export(entries), terminator: "") }
                else { try output(entries.map { ["spellAs": $0.spellAs, "misheardAs": $0.misheardAs] as [String: Any] }) }
                return 0
            }
            guard args == ["list"] || (args.count == 2 && args[0] == "get") else { printError(help); return 64 }
            let settings = try preferences(paths)
            var values: [String: Any] = [
                "dictation.style": settings.dictationStyle.rawValue,
                "dictation.cleanup": settings.appleIntelligenceCleanup,
                "dictation.learnCorrections": settings.learnFromCorrections,
                "dictation.screenVocabulary": settings.screenVocabulary,
                "dictation.retainAudio": settings.retainDictationAudio,
                "dictation.enhancedMode": settings.accessibilityEnhancedMode,
                "history.retentionDays": settings.historyRetentionDays,
                "meetings.retentionDays": settings.meetingRetentionDays,
                "meetings.audioRetentionDays": settings.meetingAudioRetentionDays,
                "meetings.live": settings.liveRollingTranscription,
                "meetings.offer": settings.offerToRecordCalls,
                "meetings.browserOffers": settings.offerBrowserCalls,
                "meetings.reminders": settings.showCalendarReminders,
                "meetings.reminderMinutes": settings.calendarReminderLead.rawValue,
                "meetings.exportMarkdown": settings.autoExportMarkdown,
                "audio.avoidBluetooth": settings.avoidBluetoothMicrophone,
                "audio.releaseWhileIdle": settings.releaseMicrophoneWhileIdle,
            ]
            for feature in DesktopLabs.Feature.allCases {
                values["labs." + feature.rawValue] = settings.desktopLabs[feature]
            }
            if args[0] == "get" {
                guard let value = values[args[1]] else { printError("Unknown setting"); return 64 }
                try output(value)
            } else { try output(values) }
            return 0
        } catch {
            printError("Could not read or decode the requested data.")
            return 6
        }
    }

    private static func dictionary(_ paths: AppPaths) throws -> [DictionaryEntry] {
        do {
            return try AtomicFile.readVersioned([DictionaryEntry].self,
                schemaVersion: JSONSettingsStore.dictionarySchemaVersion, from: paths.dictionaryFile)
        } catch StorageError.notFound { return [] }
    }

    private static func preferences(_ paths: AppPaths) throws -> AppSettings {
        do {
            return try AtomicFile.readVersioned(AppSettings.self, schemaVersion: AppSettings.schemaVersion, from: paths.settingsFile)
        } catch StorageError.notFound { return AppSettings() }
    }

    private static func output(_ value: Any) throws {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed])
        print(String(decoding: data, as: UTF8.self))
    }
}

import Foundation
import LVCore

// Hex src/macos_rune/status_item.rs and src/calendar_menu.rs.
public struct StatusMenu {
    public enum Row: Hashable, Sendable {
        case upcoming, event(Int), calendarDivider
        case warning, meetingStatus, stopMeeting, muteMeeting, copySection, recordMeeting, meetingDivider
        case dictate, cancelDictation, pasteLast, copyLast, copyRecent, browseHistory, copyMeeting
        case speechModel, vocabulary, appDivider, history, meetings, settings, quit

        public var isDivider: Bool {
            self == .calendarDivider || self == .meetingDivider || self == .appDivider
        }
    }

    public enum Meeting {
        case idle, starting, stopping
        case recording(title: String, elapsed: String, muted: Bool, canMute: Bool, hasSections: Bool)
    }

    public enum Dictation {
        case idle, recording, processing
    }

    public struct Item: Equatable {
        public var title: String
        public var visible: Bool
        public var enabled: Bool

        fileprivate init(_ title: String = "", visible: Bool = true, enabled: Bool = true) {
            self.title = title
            self.visible = visible
            self.enabled = enabled
        }
    }

    public static let calendarLimit = 5
    public static let order: [Row] = [.upcoming] + (0..<calendarLimit).map(Row.event) + [
        .calendarDivider, .warning, .meetingStatus, .stopMeeting, .muteMeeting,
        .copySection, .recordMeeting, .meetingDivider, .dictate, .cancelDictation,
        .pasteLast, .copyLast, .copyRecent, .browseHistory, .copyMeeting, .speechModel,
        .vocabulary, .appDivider, .history, .meetings, .settings, .quit,
    ]

    public var events: [String] = []
    public var warning: String?
    public var meeting: Meeting = .idle
    public var dictation: Dictation = .idle
    public var speechReady = true
    public var modelDownloadPercent: Int?
    public var hasResult = false
    public var hasHistory = false
    public var hasMeetingTranscript = false
    public var shortcuts = MenuShortcuts()

    public init() {}

    public static func compactTitle(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > 48 ? String(line.prefix(47)) + "…" : line
    }

    public var visibleRows: [Row] { Self.order.filter { self[$0].visible } }

    public subscript(row: Row) -> Item {
        switch row {
        case .upcoming: return Item("Upcoming", visible: !events.isEmpty, enabled: false)
        case .event(let index):
            return events.indices.contains(index) ? Item(events[index]) : Item(visible: false)
        case .calendarDivider: return Item(visible: !events.isEmpty)
        case .warning: return Item(warning ?? "", visible: warning != nil)
        case .meetingStatus:
            switch meeting {
            case .idle: return Item(visible: false)
            case .starting: return Item("Starting meeting…", enabled: false)
            case .stopping: return Item("Stopping…", enabled: false)
            case .recording(let title, let elapsed, let muted, _, _):
                return Item("Recording · \(Self.compactTitle(title)) · \(elapsed)\(muted ? " · Microphone muted" : "")")
            }
        case .stopMeeting:
            if case .recording = meeting { return Item("Stop & Transcribe") }
            return Item(visible: false)
        case .muteMeeting:
            if case .recording(_, _, let muted, true, _) = meeting {
                return Item(muted ? "Unmute Microphone" : "Mute Microphone")
            }
            return Item(visible: false)
        case .copySection:
            if case .recording(_, _, _, _, true) = meeting { return Item("Copy Section") }
            return Item(visible: false)
        case .recordMeeting:
            if case .idle = meeting { return Item("Record Meeting") }
            return Item(visible: false)
        case .meetingDivider, .appDivider: return Item()
        case .dictate:
            let title = switch dictation {
            case .idle: "Start Dictation"
            case .recording: "Stop Dictation"
            case .processing: "Transcribing Dictation…"
            }
            return Item(shortcuts.annotate(title, with: shortcuts.dictate), enabled: dictation == .recording || (dictation == .idle && speechReady))
        case .cancelDictation: return Item("Cancel Dictation", visible: dictation != .idle)
        case .pasteLast:
            return Item(shortcuts.annotate("Paste Last", with: shortcuts.pasteLast), visible: shortcuts.enhanced && hasResult)
        case .copyLast: return Item("Copy Last Dictation", visible: !shortcuts.enhanced && hasResult && !hasHistory)
        case .copyRecent: return Item("Copy Recent Dictation", visible: hasHistory)
        case .browseHistory:
            return Item(shortcuts.enhanced ? "Paste from History…" : "Copy from History…", visible: hasHistory)
        case .copyMeeting: return Item("Copy Last Meeting Transcript", visible: hasMeetingTranscript)
        case .speechModel: return Item(modelDownloadPercent.map { "Speech Model · \($0)%" } ?? "Speech Model")
        case .vocabulary: return Item("Vocabulary")
        case .history: return Item("History…")
        case .meetings: return Item("Meetings…")
        case .settings: return Item("Settings…")
        case .quit: return Item("Quit BellaVox")
        }
    }
}

public struct MenuShortcuts {
    public static let pasteLastHint = "⌥⇧V"
    public var enhanced: Bool
    public var dictate: String?
    public var pasteLast: String?

    public init(settings: AppSettings = AppSettings(), enhanced: Bool = false, hotkeyActive: Bool = false, copyStatus: CopyShortcutStatus = .disabled) {
        self.enhanced = enhanced
        if hotkeyActive {
            dictate = Self.triggerName(settings.hotkey.trigger)
            pasteLast = settings.hotkey.pasteLastPickerShortcut ? Self.pasteLastHint : nil
        } else if case .enabled(let registered) = copyStatus {
            dictate = registered.displayString
        }
    }

    public static func triggerName(_ trigger: HotkeyConfiguration.Trigger) -> String {
        switch trigger {
        case .rightOption: "Right Option"
        case .rightCommand: "Right Command"
        case .function: "Fn"
        case .leftControlOption: "Left Control + Option"
        }
    }

    fileprivate func annotate(_ title: String, with shortcut: String?) -> String {
        shortcut.map { "\(title)  \($0)" } ?? title
    }
}

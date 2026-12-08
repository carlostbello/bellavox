import Foundation
import LVCore

// Hex src/macos_rune/status_item.rs and src/calendar_menu.rs.
public struct StatusMenu {
    public enum Row: Hashable, Sendable {
        case upcoming, event(Int), noUpcoming, calendarDivider
        case meetingStatus, stopMeeting, muteMeeting, copySection, recordMeeting, meetingDivider
        case dictate, pause, pasteLast, copyAudio, copyRecent, copyMeeting
        case speechModel, vocabulary, appDivider, settings, quit

        public var isDivider: Bool {
            self == .calendarDivider || self == .meetingDivider || self == .appDivider
        }
    }

    public enum Meeting {
        case idle, starting, stopping, transcribing
        case recording(title: String, elapsed: String, muted: Bool, silent: Bool, canMute: Bool, hasSections: Bool)

        public var active: Bool {
            if case .idle = self { return false }
            return true
        }
    }

    public enum Dictation {
        case idle, recording, processing
    }

    public struct Event: Equatable {
        public let title: String
        public let canJoin: Bool

        public init(_ title: String, canJoin: Bool) {
            self.title = title
            self.canJoin = canJoin
        }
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
        .noUpcoming, .calendarDivider, .meetingStatus, .stopMeeting, .muteMeeting, .copySection,
        .recordMeeting, .meetingDivider, .dictate, .pause, .pasteLast, .copyAudio, .copyRecent,
        .copyMeeting, .speechModel, .vocabulary, .appDivider, .settings, .quit,
    ]

    /// nil indicates the calendar section is unavailable. An empty snapshot shows its empty row.
    public var events: [Event]?
    public var meeting: Meeting = .idle
    public var meetingsEnabled = true
    public var dictation: Dictation = .idle
    public var listenerRunning = true
    public var paused = false
    public var pasteLastBound = false
    public var hasHistory = false
    public var audioCopyEnabled = false
    public var hasAudio = false
    public var labs = DesktopLabs()

    public init() {}

    public static func compactTitle(_ text: String) -> String {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.unicodeScalars.count > 48 else { return line }
        let cut = String(line.unicodeScalars.prefix(47)).trimmingCharacters(in: .whitespacesAndNewlines)
        return cut + "…"
    }

    public static func recentTitle(_ text: String) -> String {
        compactTitle(text.split(whereSeparator: \.isWhitespace).joined(separator: " "))
    }

    public var visibleRows: [Row] { Self.order.filter { self[$0].visible } }
    public var iconShown: Bool { !labs[.hideMenuBarIcon] || meeting.active }

    public subscript(row: Row) -> Item {
        switch row {
        case .upcoming: return Item("Upcoming", visible: events != nil, enabled: false)
        case .event(let index):
            guard let events, events.indices.contains(index) else { return Item(visible: false) }
            return Item(events[index].title, enabled: events[index].canJoin)
        case .noUpcoming: return Item("No upcoming meetings", visible: events?.isEmpty == true, enabled: false)
        case .calendarDivider: return Item(visible: events != nil)
        case .meetingStatus:
            switch meeting {
            case .idle: return Item(visible: false)
            case .starting: return Item("Starting meeting recording…")
            case .stopping: return Item("Stopping…")
            case .transcribing: return Item("Transcribing meeting…")
            case .recording(let title, let elapsed, let muted, let silent, _, _):
                let note = muted ? " · Microphone muted" : silent ? " · Microphone is silent" : ""
                return Item("Recording · \(Self.compactTitle(title)) · \(elapsed)\(note)")
            }
        case .stopMeeting:
            if case .recording = meeting { return Item("Stop & Transcribe") }
            return Item(visible: false)
        case .muteMeeting:
            if case .recording(_, _, let muted, _, true, _) = meeting, labs[.muteMeeting] {
                return Item(muted ? "Unmute Microphone" : "Mute Microphone")
            }
            return Item(visible: false)
        case .copySection:
            if case .recording(_, _, _, _, _, true) = meeting { return Item("Copy Section") }
            return Item(visible: false)
        case .recordMeeting: return Item("Record Meeting", visible: meetingsEnabled && !meeting.active)
        case .meetingDivider: return Item(visible: meetingsEnabled || meeting.active)
        case .dictate:
            return Item(dictation == .recording ? "Stop Dictation" : "Start Dictation",
                        visible: labs[.dictate], enabled: dictation == .recording || listenerRunning)
        case .pause: return Item(paused ? "Resume BellaVox" : "Pause BellaVox", visible: labs[.pause])
        case .pasteLast: return Item("Paste Last Dictation")
        case .copyAudio: return Item("Copy Last Dictation Audio", visible: audioCopyEnabled, enabled: hasAudio)
        case .copyRecent: return Item("Copy Recent Dictation", visible: labs[.recent] && hasHistory)
        case .copyMeeting: return Item("Copy Last Meeting Transcript", visible: meetingsEnabled || meeting.active)
        case .speechModel: return Item("Speech Model")
        case .vocabulary: return Item("Vocabulary", visible: labs[.vocabulary])
        case .appDivider: return Item()
        case .settings: return Item("Settings…")
        case .quit: return Item("Quit BellaVox")
        }
    }

    public func keyEquivalent(for row: Row) -> String? {
        switch row {
        case .settings: ","
        case .quit: "q"
        case .pasteLast where pasteLastBound: "v"
        default: nil
        }
    }
}

public enum MenuShortcuts {
    public static let pasteLastHint = "⌥⇧V"

    public static func triggerName(_ trigger: HotkeyConfiguration.Trigger, side: HotkeyConfiguration.ShortcutSide = .right) -> String {
        switch trigger {
        case .rightOption: side == .either ? "Option" : "\(side.rawValue) Option"
        case .rightCommand: side == .either ? "Command" : "\(side.rawValue) Command"
        case .function: "Fn"
        case .leftControlOption: "Left Control + Option"
        }
    }
}

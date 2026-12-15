import Foundation

// MARK: - Settings and history

public struct AppSettings: Sendable, Codable, Equatable {
    public enum MeetingSystemAudio: Sendable, Codable, Equatable {
        case allApps
        case microphoneOnly
        case application(bundleID: String, name: String)
    }

    public enum CalendarReminderLead: Int, CaseIterable, Codable, Sendable {
        case atStart = 0, one = 1, two = 2, five = 5, ten = 10, fifteen = 15, thirty = 30

        public var seconds: TimeInterval { TimeInterval(rawValue * 60) }
    }

    public static let schemaVersion = 1
    public var hotkey: HotkeyConfiguration
    public var desktopLabs = DesktopLabs()
    public var dictationHUDPosition = DictationHUDPosition.top
    public var recordingAudioBehavior = RecordingAudioBehavior.doNothing
    public var recordingDuckVolume = 0.2
    public var appleIntelligenceCleanup: Bool
    public var screenVocabulary: Bool
    public var learnFromCorrections: Bool
    public var retainDictationAudio: Bool
    // -1 stops retaining new dictations, 0 keeps them indefinitely. Positive values are days.
    public var historyRetentionDays: Int
    public var meetingRetentionDays: Int
    public var pasteSettleMilliseconds: Int
    public var restoreClipboard: Bool
    /// Dictation styles, per-app rules and output transforms. Absent in older files (defaults).
    public var output: DictationOutputSettings
    /// Sets `NSWindow.sharingType = .none` on every floating overlay (HUD, capsule, picker).
    public var hideOverlaysFromScreenSharing: Bool
    /// Offer to record when a call app starts using the microphone.
    public var offerToRecordCalls: Bool
    public var excludedCallProviders: Set<String> = []
    public var offerBrowserCalls = true
    /// The first-launch setup assistant was finished (or skipped). Absent in older files (false),
    /// so the assistant appears once after upgrading.
    public var onboardingCompleted: Bool
    /// Opt-in "enhanced" mode: the global Right Option hotkey (Esc cancel, hold-Space mute, ⌥⇧V)
    /// and automatic paste, all of which need Accessibility. Off by default and absent in older
    /// files (false): dictation then copies its result to the clipboard for a manual ⌘V and is
    /// driven from the copy-mode global shortcut (⌃⌥D by default) or the menu bar, and
    /// Accessibility is never prompted for.
    public var accessibilityEnhancedMode: Bool
    /// Carbon `RegisterEventHotKey` global shortcut for copy mode (`⌃⌥D`, enabled by default).
    /// Absent in older files: defaults to enabled `⌃⌥D` while preserving all existing settings.
    public var copyShortcut: CopyShortcutConfiguration
    /// Transcribe meetings live into a local rolling draft while recording (uses local ASR at
    /// meeting priority; dictation always wins). Absent in older files: defaults to true.
    public var liveRollingTranscription: Bool
    /// Opt-in automatic Markdown export to a user-selected folder after finalize and edits.
    /// Exported files live outside BellaVox retention and survive meeting expiry. Default false.
    public var autoExportMarkdown: Bool
    /// Absolute path of the user-selected automatic Markdown export folder, when enabled.
    public var autoExportFolderPath: String?
    /// Separate retention window for raw CAF audio tracks (`0` = keep audio for full meeting
    /// retention). When > 0, finalized meetings older than this lose `tracks/*.caf` while keeping
    /// metadata, derived transcripts and user edits. Default 0 (disabled).
    public var meetingAudioRetentionDays: Int
    /// Show a reminder capsule shortly before an upcoming calendar meeting with a recognized call
    /// link, only when Calendar access is already granted (never prompts or auto-records).
    public var showCalendarReminders: Bool
    public var calendarReminderLead: CalendarReminderLead = .two
    public var excludedCalendarIDs: Set<String> = []
    public var hideFreeCalendarEvents = false
    public var hideUnansweredCalendarInvites = false
    public var meetingSystemAudio: MeetingSystemAudio = .allApps
    public var soundEffects: Bool
    public var soundTheme: DictationSoundSet
    public var microphoneUID: String?
    public var microphoneName: String?
    public var avoidBluetoothMicrophone: Bool
    public var releaseMicrophoneWhileIdle: Bool

    public var dictationStyle: DictationStyle {
        get { output.defaultStyle }
        set { output.defaultStyle = newValue }
    }
    public var removeFillerWords: Bool {
        get { output.removeFillerWords }
        set { output.removeFillerWords = newValue }
    }
    public var spokenFormatting: Bool {
        get { output.spokenFormatting }
        set { output.spokenFormatting = newValue }
    }

    public init(
        hotkey: HotkeyConfiguration = HotkeyConfiguration(),
        appleIntelligenceCleanup: Bool = false,
        retainDictationAudio: Bool = false,
        historyRetentionDays: Int = 7,
        meetingRetentionDays: Int = 90,
        pasteSettleMilliseconds: Int = 500,
        restoreClipboard: Bool = true,
        output: DictationOutputSettings = DictationOutputSettings(),
        dictationStyle: DictationStyle? = nil,
        removeFillerWords: Bool? = nil,
        spokenFormatting: Bool? = nil,
        hideOverlaysFromScreenSharing: Bool = true,
        offerToRecordCalls: Bool = true,
        onboardingCompleted: Bool = false,
        accessibilityEnhancedMode: Bool = false,
        copyShortcut: CopyShortcutConfiguration = CopyShortcutConfiguration(),
        liveRollingTranscription: Bool = true,
        autoExportMarkdown: Bool = false,
        autoExportFolderPath: String? = nil,
        meetingAudioRetentionDays: Int = 0,
        showCalendarReminders: Bool = true,
        screenVocabulary: Bool = true,
        learnFromCorrections: Bool = true,
        soundEffects: Bool = true,
        soundTheme: DictationSoundSet = .classic,
        microphoneUID: String? = nil,
        microphoneName: String? = nil,
        avoidBluetoothMicrophone: Bool = true,
        releaseMicrophoneWhileIdle: Bool = false
    ) {
        self.hotkey = hotkey
        self.appleIntelligenceCleanup = appleIntelligenceCleanup
        self.screenVocabulary = screenVocabulary
        self.learnFromCorrections = learnFromCorrections
        self.retainDictationAudio = retainDictationAudio
        self.historyRetentionDays = historyRetentionDays
        self.meetingRetentionDays = meetingRetentionDays
        self.pasteSettleMilliseconds = pasteSettleMilliseconds
        self.restoreClipboard = restoreClipboard
        var resolvedOutput = output
        if let dictationStyle { resolvedOutput.defaultStyle = dictationStyle }
        if let removeFillerWords { resolvedOutput.removeFillerWords = removeFillerWords }
        if let spokenFormatting { resolvedOutput.spokenFormatting = spokenFormatting }
        self.output = resolvedOutput
        self.hideOverlaysFromScreenSharing = hideOverlaysFromScreenSharing
        self.offerToRecordCalls = offerToRecordCalls
        self.onboardingCompleted = onboardingCompleted
        self.accessibilityEnhancedMode = accessibilityEnhancedMode
        self.copyShortcut = copyShortcut
        self.liveRollingTranscription = liveRollingTranscription
        self.autoExportMarkdown = autoExportMarkdown
        self.autoExportFolderPath = autoExportFolderPath
        self.meetingAudioRetentionDays = max(0, meetingAudioRetentionDays)
        self.showCalendarReminders = showCalendarReminders
        self.soundEffects = soundEffects
        self.soundTheme = soundTheme
        self.microphoneUID = microphoneUID
        self.microphoneName = microphoneName
        self.avoidBluetoothMicrophone = avoidBluetoothMicrophone
        self.releaseMicrophoneWhileIdle = releaseMicrophoneWhileIdle
    }

    private enum CodingKeys: String, CodingKey {
        case desktopLabs, dictationHUDPosition, recordingAudioBehavior, recordingDuckVolume
        case hotkey, appleIntelligenceCleanup, retainDictationAudio, historyRetentionDays, meetingRetentionDays
        case pasteSettleMilliseconds, restoreClipboard, output
        case screenVocabulary, learnFromCorrections
        case dictationStyle, removeFillerWords, spokenFormatting
        case hideOverlaysFromScreenSharing, offerToRecordCalls, onboardingCompleted
        case excludedCallProviders, offerBrowserCalls
        case accessibilityEnhancedMode, copyShortcut
        case liveRollingTranscription, autoExportMarkdown, autoExportFolderPath
        case meetingAudioRetentionDays, showCalendarReminders
        case calendarReminderLead, excludedCalendarIDs, hideFreeCalendarEvents, hideUnansweredCalendarInvites
        case meetingSystemAudio
        case soundEffects, soundTheme, microphoneUID, microphoneName
        case avoidBluetoothMicrophone, releaseMicrophoneWhileIdle
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(hotkey, forKey: .hotkey)
        try c.encode(desktopLabs, forKey: .desktopLabs)
        try c.encode(dictationHUDPosition, forKey: .dictationHUDPosition)
        try c.encode(recordingAudioBehavior, forKey: .recordingAudioBehavior)
        try c.encode(recordingDuckVolume, forKey: .recordingDuckVolume)
        try c.encode(appleIntelligenceCleanup, forKey: .appleIntelligenceCleanup)
        try c.encode(screenVocabulary, forKey: .screenVocabulary)
        try c.encode(learnFromCorrections, forKey: .learnFromCorrections)
        try c.encode(retainDictationAudio, forKey: .retainDictationAudio)
        try c.encode(historyRetentionDays, forKey: .historyRetentionDays)
        try c.encode(meetingRetentionDays, forKey: .meetingRetentionDays)
        try c.encode(pasteSettleMilliseconds, forKey: .pasteSettleMilliseconds)
        try c.encode(restoreClipboard, forKey: .restoreClipboard)
        try c.encode(output, forKey: .output)
        try c.encode(hideOverlaysFromScreenSharing, forKey: .hideOverlaysFromScreenSharing)
        try c.encode(offerToRecordCalls, forKey: .offerToRecordCalls)
        try c.encode(excludedCallProviders.sorted(), forKey: .excludedCallProviders)
        try c.encode(offerBrowserCalls, forKey: .offerBrowserCalls)
        try c.encode(onboardingCompleted, forKey: .onboardingCompleted)
        try c.encode(accessibilityEnhancedMode, forKey: .accessibilityEnhancedMode)
        try c.encode(copyShortcut, forKey: .copyShortcut)
        try c.encode(liveRollingTranscription, forKey: .liveRollingTranscription)
        try c.encode(autoExportMarkdown, forKey: .autoExportMarkdown)
        try c.encodeIfPresent(autoExportFolderPath, forKey: .autoExportFolderPath)
        try c.encode(meetingAudioRetentionDays, forKey: .meetingAudioRetentionDays)
        try c.encode(showCalendarReminders, forKey: .showCalendarReminders)
        try c.encode(calendarReminderLead, forKey: .calendarReminderLead)
        try c.encode(excludedCalendarIDs.sorted(), forKey: .excludedCalendarIDs)
        try c.encode(hideFreeCalendarEvents, forKey: .hideFreeCalendarEvents)
        try c.encode(hideUnansweredCalendarInvites, forKey: .hideUnansweredCalendarInvites)
        try c.encode(meetingSystemAudio, forKey: .meetingSystemAudio)
        try c.encode(soundEffects, forKey: .soundEffects)
        try c.encode(soundTheme, forKey: .soundTheme)
        try c.encodeIfPresent(microphoneUID, forKey: .microphoneUID)
        try c.encodeIfPresent(microphoneName, forKey: .microphoneName)
        try c.encode(avoidBluetoothMicrophone, forKey: .avoidBluetoothMicrophone)
        try c.encode(releaseMicrophoneWhileIdle, forKey: .releaseMicrophoneWhileIdle)
    }

    /// Tolerant decoding: a key missing from an older settings file takes its default, so adding
    /// a setting never resets the user's existing ones.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        desktopLabs = (try? c.decodeIfPresent(DesktopLabs.self, forKey: .desktopLabs)) ?? d.desktopLabs
        dictationHUDPosition = (try? c.decodeIfPresent(DictationHUDPosition.self, forKey: .dictationHUDPosition)) ?? d.dictationHUDPosition
        recordingAudioBehavior = (try? c.decodeIfPresent(RecordingAudioBehavior.self, forKey: .recordingAudioBehavior)) ?? d.recordingAudioBehavior
        recordingDuckVolume = min(1, max(0, (try? c.decodeIfPresent(Double.self, forKey: .recordingDuckVolume)) ?? d.recordingDuckVolume))
        hotkey = try c.decodeIfPresent(HotkeyConfiguration.self, forKey: .hotkey) ?? d.hotkey
        appleIntelligenceCleanup = try c.decodeIfPresent(Bool.self, forKey: .appleIntelligenceCleanup) ?? d.appleIntelligenceCleanup
        screenVocabulary = try c.decodeIfPresent(Bool.self, forKey: .screenVocabulary) ?? d.screenVocabulary
        learnFromCorrections = try c.decodeIfPresent(Bool.self, forKey: .learnFromCorrections) ?? d.learnFromCorrections
        retainDictationAudio = try c.decodeIfPresent(Bool.self, forKey: .retainDictationAudio) ?? d.retainDictationAudio
        historyRetentionDays = try c.decodeIfPresent(Int.self, forKey: .historyRetentionDays) ?? d.historyRetentionDays
        meetingRetentionDays = try c.decodeIfPresent(Int.self, forKey: .meetingRetentionDays) ?? d.meetingRetentionDays
        let savedPasteSettle = try c.decodeIfPresent(Int.self, forKey: .pasteSettleMilliseconds)
        // The old 180 ms default was written to disk even with no user override.
        pasteSettleMilliseconds = savedPasteSettle == 180 ? d.pasteSettleMilliseconds
            : savedPasteSettle ?? d.pasteSettleMilliseconds
        restoreClipboard = try c.decodeIfPresent(Bool.self, forKey: .restoreClipboard) ?? d.restoreClipboard
        var decodedOutput = try c.decodeIfPresent(DictationOutputSettings.self, forKey: .output) ?? d.output
        if !c.contains(.output) {
            if let style = try? c.decodeIfPresent(DictationStyle.self, forKey: .dictationStyle) {
                decodedOutput.defaultStyle = style
            }
            if let fillers = try c.decodeIfPresent(Bool.self, forKey: .removeFillerWords) {
                decodedOutput.removeFillerWords = fillers
            }
            if let formatting = try c.decodeIfPresent(Bool.self, forKey: .spokenFormatting) {
                decodedOutput.spokenFormatting = formatting
            }
        }
        output = decodedOutput
        hideOverlaysFromScreenSharing = try c.decodeIfPresent(Bool.self, forKey: .hideOverlaysFromScreenSharing) ?? d.hideOverlaysFromScreenSharing
        offerToRecordCalls = try c.decodeIfPresent(Bool.self, forKey: .offerToRecordCalls) ?? d.offerToRecordCalls
        excludedCallProviders = try c.decodeIfPresent(Set<String>.self, forKey: .excludedCallProviders) ?? []
        offerBrowserCalls = try c.decodeIfPresent(Bool.self, forKey: .offerBrowserCalls) ?? true
        onboardingCompleted = (try? c.decodeIfPresent(Bool.self, forKey: .onboardingCompleted)) ?? d.onboardingCompleted
        // Never turned on implicitly: a missing or unreadable value means the default copy mode.
        accessibilityEnhancedMode = (try? c.decodeIfPresent(Bool.self, forKey: .accessibilityEnhancedMode)) ?? false
        copyShortcut = (try? c.decodeIfPresent(CopyShortcutConfiguration.self, forKey: .copyShortcut)) ?? d.copyShortcut
        liveRollingTranscription = (try? c.decodeIfPresent(Bool.self, forKey: .liveRollingTranscription)) ?? d.liveRollingTranscription
        autoExportMarkdown = (try? c.decodeIfPresent(Bool.self, forKey: .autoExportMarkdown)) ?? false
        autoExportFolderPath = (try? c.decodeIfPresent(String.self, forKey: .autoExportFolderPath)) ?? nil
        meetingAudioRetentionDays = max(0, (try? c.decodeIfPresent(Int.self, forKey: .meetingAudioRetentionDays)) ?? 0)
        showCalendarReminders = (try? c.decodeIfPresent(Bool.self, forKey: .showCalendarReminders)) ?? d.showCalendarReminders
        calendarReminderLead = (try? c.decode(CalendarReminderLead.self, forKey: .calendarReminderLead)) ?? .two
        excludedCalendarIDs = Set((try? c.decode([String].self, forKey: .excludedCalendarIDs)) ?? [])
        hideFreeCalendarEvents = (try? c.decode(Bool.self, forKey: .hideFreeCalendarEvents)) ?? false
        hideUnansweredCalendarInvites = (try? c.decode(Bool.self, forKey: .hideUnansweredCalendarInvites)) ?? false
        if c.contains(.meetingSystemAudio) {
            meetingSystemAudio = (try? c.decode(MeetingSystemAudio.self, forKey: .meetingSystemAudio)) ?? .microphoneOnly
        }
        soundEffects = (try? c.decodeIfPresent(Bool.self, forKey: .soundEffects)) ?? d.soundEffects
        soundTheme = (try? c.decodeIfPresent(DictationSoundSet.self, forKey: .soundTheme)) ?? d.soundTheme
        microphoneUID = try? c.decodeIfPresent(String.self, forKey: .microphoneUID)
        microphoneName = try? c.decodeIfPresent(String.self, forKey: .microphoneName)
        avoidBluetoothMicrophone = (try? c.decodeIfPresent(Bool.self, forKey: .avoidBluetoothMicrophone)) ?? d.avoidBluetoothMicrophone
        releaseMicrophoneWhileIdle = (try? c.decodeIfPresent(Bool.self, forKey: .releaseMicrophoneWhileIdle)) ?? d.releaseMicrophoneWhileIdle
    }
}

public enum DictationRetention {
    public static let off = -1
    public static let choices = [off, 1, 7, 30, 0]

    public static func label(_ days: Int) -> String {
        switch days {
        case off: "Off"
        case 0: "Forever"
        case 1: "24 hours"
        default: "\(days) days"
        }
    }
}

public struct DictationEntry: Sendable, Codable, Equatable, Identifiable {
    public let id: UUID
    public let createdAt: Date
    public let rawText: String
    public let finalText: String
    public let cleanupApplied: Bool
    public let outcome: String
    public let durationSeconds: Double
    /// Bundle identifier of the app the dictation targeted, when known. Optional and absent in
    /// entries written before it existed (decodes as nil), so the history schema is unchanged.
    public let targetBundleID: String?
    public init(id: UUID = UUID(), createdAt: Date = Date(), rawText: String, finalText: String, cleanupApplied: Bool, outcome: String, durationSeconds: Double, targetBundleID: String? = nil) {
        self.id = id
        self.createdAt = createdAt
        self.rawText = rawText
        self.finalText = finalText
        self.cleanupApplied = cleanupApplied
        self.outcome = outcome
        self.durationSeconds = durationSeconds
        self.targetBundleID = targetBundleID
    }
}

public protocol SettingsStoring: Sendable {
    func loadSettings() async -> AppSettings
    func saveSettings(_ settings: AppSettings) async throws
    func loadDictionary() async -> [DictionaryEntry]
    func saveDictionary(_ entries: [DictionaryEntry]) async throws
}

public protocol HistoryStoring: Sendable {
    func append(_ entry: DictationEntry) async throws
    func append(_ entry: DictationEntry, audio: AudioSpan) async throws
    func recordingURL(for id: UUID) async -> URL?
    func last() async throws -> DictationEntry?
    func recent(limit: Int) async throws -> [DictationEntry]
    func delete(_ id: UUID) async throws
    /// Deletes every entry whose id is in `ids` (unknown ids are ignored).
    func delete(ids: Set<UUID>) async throws
    func purge(olderThan: Date) async throws
    func deleteAll() async throws
}

extension HistoryStoring {
    public func append(_ entry: DictationEntry, audio: AudioSpan) async throws {
        try await append(entry)
    }

    public func recordingURL(for id: UUID) async -> URL? { nil }

    /// Default: one `delete(_:)` per id. Stores should override with a single write.
    public func delete(ids: Set<UUID>) async throws {
        for id in ids { try await delete(id) }
    }
}

// MARK: - Meetings

public struct MeetingID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let raw: UUID
    public init(_ raw: UUID = UUID()) { self.raw = raw }
    public var description: String { raw.uuidString }
}

public struct MeetingHeader: Sendable, Codable, Equatable {
    public static let schemaVersion = 1
    public var id: MeetingID
    public var title: String
    public var createdAt: Date
    /// Host time that maps to t = 0 for every track.
    public var origin: HostTime
    public var sources: [CaptureSourceID]
    public var gaps: [CaptureSourceID: [TimelineGap]]
    public var endedAt: Date?
    // Meeting intelligence (added after schema v1). Optional so headers written before these
    // fields existed still decode (synthesized `Decodable` uses `decodeIfPresent` for optionals).
    /// Calendar event the meeting was started from or matched to.
    public var calendar: MeetingCalendarContext?
    /// Generated title + summary; provisional during recording, final after finalize.
    public var notes: MeetingNotes?
    /// Live chapters, ordered by start time.
    public var chapters: [MeetingChapter]?
    /// User-defined labels. Older headers omit this field.
    public var tags: [String]?
    public static let maximumTags = 20
    public static let maximumTagLength = 80

    public static func tagKey(_ tag: String) -> String {
        tag.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    public static func normalizedTags(_ tags: [String]) -> [String] {
        var seen: Set<String> = []
        var labels: [String] = []
        for tag in tags {
            let collapsed = tag.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let label = String(collapsed.unicodeScalars.prefix(maximumTagLength)).trimmingCharacters(in: .whitespaces)
            guard !label.isEmpty, seen.insert(tagKey(label)).inserted else { continue }
            labels.append(label)
            if labels.count == maximumTags { break }
        }
        return labels
    }
    /// Number of automatic launch recovery attempts made for an interrupted recording (max 2).
    /// Optional so headers written before recovery existed decode with `nil`.
    public var recoveryAttempts: Int?
    public var pendingFinalization: Bool?
    public init(id: MeetingID = MeetingID(), title: String, createdAt: Date = Date(), origin: HostTime, sources: [CaptureSourceID], gaps: [CaptureSourceID: [TimelineGap]] = [:], endedAt: Date? = nil, calendar: MeetingCalendarContext? = nil, notes: MeetingNotes? = nil, chapters: [MeetingChapter]? = nil, recoveryAttempts: Int? = nil, tags: [String]? = nil) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.origin = origin
        self.sources = sources
        self.gaps = gaps
        self.endedAt = endedAt
        self.calendar = calendar
        self.notes = notes
        self.chapters = chapters
        self.recoveryAttempts = recoveryAttempts
        self.tags = tags
    }
}

/// Lifecycle state of a meeting's readable transcript.
public enum MeetingTranscriptState: String, Sendable, Codable, Equatable {
    case none
    case inProgress = "in_progress"
    case interrupted
    case final
}

/// Durable rolling transcript draft published atomically while a meeting is recording.
/// One published rewrite of a rolling draft: at `revision`, segments from `fromSeconds` on were
/// changed or removed.
public struct RollingRewrite: Sendable, Codable, Equatable {
    public let revision: Int
    public let fromSeconds: Double
    public init(revision: Int, fromSeconds: Double) {
        self.revision = revision
        self.fromSeconds = fromSeconds
    }
}

/// Superseded by `DerivedTranscript` once `MeetingFinalizer` publishes the final run.
public struct RollingTranscript: Sendable, Codable, Equatable {
    public static let schemaVersion = 1
    /// Unique identifier for the live rolling session.
    public let sessionID: UUID
    /// Monotonically increasing revision number; bumped on every atomic publish.
    public var revision: Int
    public var updatedAt: Date
    public var asrModel: ModelDescriptor?
    /// Settled audio coverage in seconds per capture source.
    public var coveredSecondsBySource: [CaptureSourceID: Double]
    /// Overall settled coverage in seconds.
    public var coveredSeconds: Double
    /// Settled, closed-sentence segments in meeting timeline order.
    public var segments: [TranscriptSegment]
    /// Revision at which any earlier segment was rewritten (e.g., delayed echo suppression).
    public var lastRewriteRevision: Int
    /// Earliest timestamp (seconds) affected by the last rewrite, if any.
    public var lastRewriteFromSeconds: Double?
    /// Every rewrite published after `rewriteHistoryBaseRevision`, oldest first (bounded), so a
    /// reader holding an older revision can tell whether *any* later rewrite touched what it
    /// already read, not only the latest one. Nil in drafts written before this field existed:
    /// readers then treat any rewrite newer than their revision as affecting them.
    public var rewriteHistory: [RollingRewrite]?
    /// Rewrites at or before this revision may have been pruned from `rewriteHistory`.
    public var rewriteHistoryBaseRevision: Int?
    /// True per source only after Stop drained its audio, ASR and pending sentences.
    /// Absent in older drafts, which require offline transcription.
    public var completeBySource: [CaptureSourceID: Bool]?
    /// Re-decode from raw tracks when rolling used an experimental microphone path.
    public var experimentalMic: Bool?
    /// True when backlog shedding or ASR errors skipped any live audio.
    public var isIncomplete: Bool
    /// Non-fatal rolling status or error message (content-free, safe for UI/MCP).
    public var errorMessage: String?

    public init(
        sessionID: UUID = UUID(),
        revision: Int = 0,
        updatedAt: Date = Date(),
        asrModel: ModelDescriptor? = nil,
        coveredSecondsBySource: [CaptureSourceID: Double] = [:],
        coveredSeconds: Double = 0,
        segments: [TranscriptSegment] = [],
        lastRewriteRevision: Int = 0,
        lastRewriteFromSeconds: Double? = nil,
        rewriteHistory: [RollingRewrite]? = nil,
        rewriteHistoryBaseRevision: Int? = nil,
        isIncomplete: Bool = false,
        completeBySource: [CaptureSourceID: Bool]? = nil,
        experimentalMic: Bool? = nil,
        errorMessage: String? = nil
    ) {
        self.sessionID = sessionID
        self.revision = revision
        self.updatedAt = updatedAt
        self.asrModel = asrModel
        self.coveredSecondsBySource = coveredSecondsBySource
        self.coveredSeconds = coveredSeconds
        self.segments = segments
        self.lastRewriteRevision = lastRewriteRevision
        self.lastRewriteFromSeconds = lastRewriteFromSeconds
        self.rewriteHistory = rewriteHistory
        self.rewriteHistoryBaseRevision = rewriteHistoryBaseRevision
        self.isIncomplete = isIncomplete
        self.completeBySource = completeBySource
        self.experimentalMic = experimentalMic
        self.errorMessage = errorMessage
    }
}

/// Stable speaker key: model slot namespaced by source track, e.g. `systemAudio#2`.
public struct SpeakerKey: Hashable, Sendable, Codable, CustomStringConvertible {
    public let source: CaptureSourceID
    public let slot: Int
    public init(source: CaptureSourceID, slot: Int) {
        self.source = source
        self.slot = slot
    }
    public var description: String { "\(source.rawValue)#\(slot)" }
}

public enum Attribution: Sendable, Codable, Hashable {
    case speaker(SpeakerKey)
    case overlap([SpeakerKey])
    case unknown(CaptureSourceID)
}

public struct TranscriptSegment: Sendable, Codable, Equatable, Identifiable {
    /// Stable ID: derived deterministically from source + start sample so reprocessing can re-anchor edits.
    public let id: String
    public let source: CaptureSourceID
    public let attribution: Attribution
    /// Seconds from meeting origin.
    public let start: Double
    public let end: Double
    public let text: String
    public let words: [TimedWord]
    public init(id: String, source: CaptureSourceID, attribution: Attribution, start: Double, end: Double, text: String, words: [TimedWord]) {
        self.id = id
        self.source = source
        self.attribution = attribution
        self.start = start
        self.end = end
        self.text = text
        self.words = words
    }
}

/// Immutable model output for one finalize run.
public struct DerivedTranscript: Sendable, Codable, Equatable {
    public static let schemaVersion = 1
    public let runID: UUID
    public let createdAt: Date
    public let asrModel: ModelDescriptor
    public let diarizerModel: ModelDescriptor?
    public let segments: [TranscriptSegment]
    /// Sources whose diarizer used every slot (possible merged speakers).
    public let saturatedSources: [CaptureSourceID]
    public init(runID: UUID = UUID(), createdAt: Date = Date(), asrModel: ModelDescriptor, diarizerModel: ModelDescriptor?, segments: [TranscriptSegment], saturatedSources: [CaptureSourceID]) {
        self.runID = runID
        self.createdAt = createdAt
        self.asrModel = asrModel
        self.diarizerModel = diarizerModel
        self.segments = segments
        self.saturatedSources = saturatedSources
    }
}

/// User edits, stored separately from derived output and keyed by stable IDs.
public struct MeetingEdits: Sendable, Codable, Equatable {
    public static let schemaVersion = 1
    public var textOverrides: [String: String]
    public var speakerNames: [SpeakerKey: String]
    /// Merged speaker -> canonical speaker.
    public var speakerMerges: [SpeakerKey: SpeakerKey]
    /// Segment id -> reassigned speaker.
    public var segmentSpeaker: [String: SpeakerKey]
    /// Segment ids the user removed from the transcript. The derived output is never modified,
    /// so a deleted segment can always be restored.
    public var deletedSegments: Set<String>
    public init(textOverrides: [String: String] = [:], speakerNames: [SpeakerKey: String] = [:], speakerMerges: [SpeakerKey: SpeakerKey] = [:], segmentSpeaker: [String: SpeakerKey] = [:], deletedSegments: Set<String> = []) {
        self.textOverrides = textOverrides
        self.speakerNames = speakerNames
        self.speakerMerges = speakerMerges
        self.segmentSpeaker = segmentSpeaker
        self.deletedSegments = deletedSegments
    }

    private enum CodingKeys: String, CodingKey {
        case textOverrides, speakerNames, speakerMerges, segmentSpeaker, deletedSegments
    }

    /// `deletedSegments` is optional on disk so edits written by earlier builds still load.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        textOverrides = try c.decode([String: String].self, forKey: .textOverrides)
        speakerNames = try c.decode([SpeakerKey: String].self, forKey: .speakerNames)
        speakerMerges = try c.decode([SpeakerKey: SpeakerKey].self, forKey: .speakerMerges)
        segmentSpeaker = try c.decode([String: SpeakerKey].self, forKey: .segmentSpeaker)
        deletedSegments = try c.decodeIfPresent(Set<String>.self, forKey: .deletedSegments) ?? []
    }
}

public struct MeetingDocument: Sendable, Equatable {
    public let header: MeetingHeader
    public let derived: DerivedTranscript?
    public let rolling: RollingTranscript?
    public let isRecordingActive: Bool
    public let edits: MeetingEdits
    public let trackURLs: [CaptureSourceID: URL]
    public init(
        header: MeetingHeader,
        derived: DerivedTranscript?,
        edits: MeetingEdits,
        trackURLs: [CaptureSourceID: URL],
        rolling: RollingTranscript? = nil,
        isRecordingActive: Bool = false
    ) {
        self.header = header
        self.derived = derived
        self.rolling = rolling
        self.isRecordingActive = isRecordingActive
        self.edits = edits
        self.trackURLs = trackURLs
    }

    public var transcriptState: MeetingTranscriptState {
        if derived != nil { return .final }
        if isRecordingActive { return .inProgress }
        if header.endedAt == nil { return .interrupted }
        return .none
    }
}

/// Handle representing an exclusive advisory lock held while a meeting is actively recording.
/// Releasing the handle (or process exit/crash) unlocks the meeting immediately.
public protocol MeetingLockHandle: Sendable {
    func release() async
}

public struct TrackSummary: Sendable, Codable, Equatable {
    public let source: CaptureSourceID
    public let sampleCount: Int64
    public let gaps: [TimelineGap]
    public init(source: CaptureSourceID, sampleCount: Int64, gaps: [TimelineGap]) {
        self.source = source
        self.sampleCount = sampleCount
        self.gaps = gaps
    }
}

/// Writes one canonical 16 kHz mono track. Samples are placed by host time relative to the
/// meeting origin; a gap is zero-filled so track time stays equal to meeting time.
public protocol TrackWriting: Sendable {
    func append(_ chunk: PCMChunk) async throws
    func mark(_ gap: TimelineGap) async throws
    func close() async throws -> TrackSummary
}

public protocol MeetingStoring: Sendable {
    func create(_ header: MeetingHeader) async throws
    func updateHeader(_ header: MeetingHeader) async throws
    func trackWriter(_ id: MeetingID, source: CaptureSourceID, origin: HostTime) async throws -> any TrackWriting
    /// Reads a track as canonical samples (for finalize and playback).
    func readTrack(_ id: MeetingID, source: CaptureSourceID) async throws -> [Float]
    /// Reads `frames` of a track (clamped to its length) without decoding the rest, so long
    /// meetings can be processed in bounded windows.
    func readTrack(_ id: MeetingID, source: CaptureSourceID, frames: Range<Int>) async throws -> [Float]
    /// Number of canonical frames currently written to a track (0 if absent).
    func trackFrameCount(_ id: MeetingID, source: CaptureSourceID) async throws -> Int64
    /// Atomically persists the live rolling transcript draft without touching tracks, derived runs or edits.
    func saveRolling(_ transcript: RollingTranscript, for id: MeetingID) async throws
    /// Reads the live rolling transcript draft, or nil when absent.
    func loadRolling(_ id: MeetingID) async throws -> RollingTranscript?
    /// Acquires an exclusive advisory lock for an actively recording meeting.
    func acquireActiveLock(_ id: MeetingID) async throws -> (any MeetingLockHandle)?
    /// Returns true iff an active recording lock is currently held for `id`.
    func isActiveLockHeld(_ id: MeetingID) async -> Bool
    /// Writes derived output to a new run directory then atomically switches `current`.
    func publishDerived(_ transcript: DerivedTranscript, for id: MeetingID) async throws
    func hasPublication(_ id: MeetingID) async throws -> Bool
    func loadDocument(_ id: MeetingID) async throws -> MeetingDocument
    func meetingHeader(_ id: MeetingID) async throws -> MeetingHeader
    func saveEdits(_ edits: MeetingEdits, for id: MeetingID) async throws
    func list() async throws -> [MeetingHeader]
    func delete(_ id: MeetingID) async throws
    func purge(olderThan: Date) async throws
    /// Removes raw audio tracks (`tracks/*.caf`) for finalized meetings older than `cutoff`,
    /// preserving headers, derived transcripts and edits. Active or unfinalized meetings are kept.
    func purgeAudioTracks(olderThan cutoff: Date) async throws
}

extension MeetingStoring {
    public func hasPublication(_ id: MeetingID) async throws -> Bool {
        try await loadDocument(id).derived != nil
    }

    public func meetingHeader(_ id: MeetingID) async throws -> MeetingHeader { try await loadDocument(id).header }

    /// Default: decode the whole track and slice. Stores backed by files override this with a
    /// windowed read.
    public func readTrack(_ id: MeetingID, source: CaptureSourceID, frames: Range<Int>) async throws -> [Float] {
        let all = try await readTrack(id, source: source)
        let lower = min(max(0, frames.lowerBound), all.count)
        let upper = min(max(lower, frames.upperBound), all.count)
        return Array(all[lower..<upper])
    }

    public func trackFrameCount(_ id: MeetingID, source: CaptureSourceID) async throws -> Int64 {
        do {
            return Int64(try await readTrack(id, source: source).count)
        } catch StorageError.notFound {
            return 0
        }
    }

    public func saveRolling(_ transcript: RollingTranscript, for id: MeetingID) async throws {}
    public func loadRolling(_ id: MeetingID) async throws -> RollingTranscript? { nil }
    public func acquireActiveLock(_ id: MeetingID) async throws -> (any MeetingLockHandle)? { nil }
    public func isActiveLockHeld(_ id: MeetingID) async -> Bool { false }
    public func purgeAudioTracks(olderThan cutoff: Date) async throws {}
}

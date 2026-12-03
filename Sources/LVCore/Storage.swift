import Foundation

// MARK: - Settings and history

public struct AppSettings: Sendable, Codable, Equatable {
    public static let schemaVersion = 1
    public var hotkey: HotkeyConfiguration
    public var appleIntelligenceCleanup: Bool
    public var retainDictationAudio: Bool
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
        historyRetentionDays: Int = 30,
        meetingRetentionDays: Int = 90,
        pasteSettleMilliseconds: Int = 180,
        restoreClipboard: Bool = true,
        output: DictationOutputSettings = DictationOutputSettings(),
        dictationStyle: DictationStyle? = nil,
        removeFillerWords: Bool? = nil,
        spokenFormatting: Bool? = nil,
        hideOverlaysFromScreenSharing: Bool = true,
        offerToRecordCalls: Bool = true,
        onboardingCompleted: Bool = false,
        accessibilityEnhancedMode: Bool = false,
        copyShortcut: CopyShortcutConfiguration = CopyShortcutConfiguration()
    ) {
        self.hotkey = hotkey
        self.appleIntelligenceCleanup = appleIntelligenceCleanup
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
    }

    private enum CodingKeys: String, CodingKey {
        case hotkey, appleIntelligenceCleanup, retainDictationAudio, historyRetentionDays, meetingRetentionDays
        case pasteSettleMilliseconds, restoreClipboard, output
        case dictationStyle, removeFillerWords, spokenFormatting
        case hideOverlaysFromScreenSharing, offerToRecordCalls, onboardingCompleted
        case accessibilityEnhancedMode, copyShortcut
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(hotkey, forKey: .hotkey)
        try c.encode(appleIntelligenceCleanup, forKey: .appleIntelligenceCleanup)
        try c.encode(retainDictationAudio, forKey: .retainDictationAudio)
        try c.encode(historyRetentionDays, forKey: .historyRetentionDays)
        try c.encode(meetingRetentionDays, forKey: .meetingRetentionDays)
        try c.encode(pasteSettleMilliseconds, forKey: .pasteSettleMilliseconds)
        try c.encode(restoreClipboard, forKey: .restoreClipboard)
        try c.encode(output, forKey: .output)
        try c.encode(hideOverlaysFromScreenSharing, forKey: .hideOverlaysFromScreenSharing)
        try c.encode(offerToRecordCalls, forKey: .offerToRecordCalls)
        try c.encode(onboardingCompleted, forKey: .onboardingCompleted)
        try c.encode(accessibilityEnhancedMode, forKey: .accessibilityEnhancedMode)
        try c.encode(copyShortcut, forKey: .copyShortcut)
    }

    /// Tolerant decoding: a key missing from an older settings file takes its default, so adding
    /// a setting never resets the user's existing ones.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        hotkey = try c.decodeIfPresent(HotkeyConfiguration.self, forKey: .hotkey) ?? d.hotkey
        appleIntelligenceCleanup = try c.decodeIfPresent(Bool.self, forKey: .appleIntelligenceCleanup) ?? d.appleIntelligenceCleanup
        retainDictationAudio = try c.decodeIfPresent(Bool.self, forKey: .retainDictationAudio) ?? d.retainDictationAudio
        historyRetentionDays = try c.decodeIfPresent(Int.self, forKey: .historyRetentionDays) ?? d.historyRetentionDays
        meetingRetentionDays = try c.decodeIfPresent(Int.self, forKey: .meetingRetentionDays) ?? d.meetingRetentionDays
        pasteSettleMilliseconds = try c.decodeIfPresent(Int.self, forKey: .pasteSettleMilliseconds) ?? d.pasteSettleMilliseconds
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
        onboardingCompleted = (try? c.decodeIfPresent(Bool.self, forKey: .onboardingCompleted)) ?? d.onboardingCompleted
        // Never turned on implicitly: a missing or unreadable value means the default copy mode.
        accessibilityEnhancedMode = (try? c.decodeIfPresent(Bool.self, forKey: .accessibilityEnhancedMode)) ?? false
        copyShortcut = (try? c.decodeIfPresent(CopyShortcutConfiguration.self, forKey: .copyShortcut)) ?? d.copyShortcut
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
    func last() async throws -> DictationEntry?
    func recent(limit: Int) async throws -> [DictationEntry]
    func delete(_ id: UUID) async throws
    /// Deletes every entry whose id is in `ids` (unknown ids are ignored).
    func delete(ids: Set<UUID>) async throws
    func purge(olderThan: Date) async throws
    func deleteAll() async throws
}

extension HistoryStoring {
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
    public init(id: MeetingID = MeetingID(), title: String, createdAt: Date = Date(), origin: HostTime, sources: [CaptureSourceID], gaps: [CaptureSourceID: [TimelineGap]] = [:], endedAt: Date? = nil, calendar: MeetingCalendarContext? = nil, notes: MeetingNotes? = nil, chapters: [MeetingChapter]? = nil) {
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
    public let edits: MeetingEdits
    public let trackURLs: [CaptureSourceID: URL]
    public init(header: MeetingHeader, derived: DerivedTranscript?, edits: MeetingEdits, trackURLs: [CaptureSourceID: URL]) {
        self.header = header
        self.derived = derived
        self.edits = edits
        self.trackURLs = trackURLs
    }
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
    /// Writes derived output to a new run directory then atomically switches `current`.
    func publishDerived(_ transcript: DerivedTranscript, for id: MeetingID) async throws
    func loadDocument(_ id: MeetingID) async throws -> MeetingDocument
    func saveEdits(_ edits: MeetingEdits, for id: MeetingID) async throws
    func list() async throws -> [MeetingHeader]
    func delete(_ id: MeetingID) async throws
    func purge(olderThan: Date) async throws
}

extension MeetingStoring {
    /// Default: decode the whole track and slice. Stores backed by files override this with a
    /// windowed read.
    public func readTrack(_ id: MeetingID, source: CaptureSourceID, frames: Range<Int>) async throws -> [Float] {
        let all = try await readTrack(id, source: source)
        let lower = min(max(0, frames.lowerBound), all.count)
        let upper = min(max(lower, frames.upperBound), all.count)
        return Array(all[lower..<upper])
    }
}

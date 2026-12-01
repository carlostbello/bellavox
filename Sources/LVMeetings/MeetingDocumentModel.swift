import Foundation
import LVCore

/// One display row: a derived segment with the user's edits overlaid.
public struct MeetingRow: Sendable, Equatable, Identifiable {
    public let id: String
    public let source: CaptureSourceID
    /// Effective canonical speaker after reassignment and merges; nil for unknown/overlap.
    public let speaker: SpeakerKey?
    public let speakerLabel: String
    public let sourceBadge: String
    public let start: Double
    public let end: Double
    public let text: String
    public let modelText: String
    public let isTextEdited: Bool
    public let isReassigned: Bool
    public let isOverlap: Bool
    public let isUnknown: Bool
}

public struct SpeakerSummary: Sendable, Equatable, Identifiable {
    public var id: SpeakerKey { key }
    public let key: SpeakerKey
    public let label: String
    public let defaultLabel: String
    public let sourceBadge: String
    public let segmentCount: Int
    public let isRenamed: Bool
    /// Speakers merged into this one (unmerge candidates).
    public let mergedFrom: [SpeakerKey]
}

public enum MeetingEditOperation: Sendable, Equatable {
    case editText(segmentID: String, text: String)
    case renameSpeaker(SpeakerKey, name: String)
    case mergeSpeaker(SpeakerKey, into: SpeakerKey)
    case unmergeSpeaker(SpeakerKey)
    /// `nil` restores the model's attribution.
    case reassignSegment(segmentID: String, to: SpeakerKey?)
    /// Hides a segment from the transcript and every export. The derived output is untouched.
    case deleteSegment(segmentID: String)
    case restoreSegment(segmentID: String)
    case restoreAllSegments
}

/// Derived transcript + edits overlay. Pure value; `MeetingEditor` persists changes.
///
/// Default speaker names are "Speaker N", numbered by first appearance of the model's speaker in
/// this meeting (across both tracks). Numbers are stable under merges and reassignment, so a
/// merge never renumbers other speakers. Every speaker carries a source badge (Mic / System):
/// the track is an attribute, never the label.
public struct MeetingDocumentModel: Sendable, Equatable {
    public let header: MeetingHeader
    public let derived: DerivedTranscript?
    public private(set) var edits: MeetingEdits
    public let trackURLs: [CaptureSourceID: URL]
    private let numbering: [SpeakerKey: Int]

    public init(header: MeetingHeader, derived: DerivedTranscript?, edits: MeetingEdits, trackURLs: [CaptureSourceID: URL] = [:]) {
        self.header = header
        self.derived = derived
        self.edits = edits
        self.trackURLs = trackURLs
        self.numbering = Self.computeNumbering(derived: derived, edits: edits)
    }

    public init(document: MeetingDocument) {
        self.init(header: document.header, derived: document.derived, edits: document.edits, trackURLs: document.trackURLs)
    }

    public static func sourceBadge(_ source: CaptureSourceID) -> String {
        switch source {
        case .microphone: return "Mic"
        case .systemAudio: return "System"
        }
    }

    public var hasTranscript: Bool { derived != nil }
    public var saturatedSources: [CaptureSourceID] { derived?.saturatedSources ?? [] }
    public var segments: [TranscriptSegment] { derived?.segments ?? [] }

    /// Number of text overrides / reassignments whose segment no longer exists (e.g. after a
    /// reprocess produced different segment boundaries). They are kept, not discarded.
    public var orphanedEditCount: Int {
        let ids = Set(segments.map(\.id))
        let text = edits.textOverrides.keys.filter { !ids.contains($0) }.count
        let reassigned = edits.segmentSpeaker.keys.filter { !ids.contains($0) }.count
        let deleted = edits.deletedSegments.filter { !ids.contains($0) }.count
        return text + reassigned + deleted
    }

    /// Segments the user deleted that still exist in the current derived output.
    public var deletedSegmentCount: Int {
        segments.filter { edits.deletedSegments.contains($0.id) }.count
    }

    // MARK: - Speakers

    /// Follows merges to the canonical speaker. Cycle-safe.
    public func canonical(_ key: SpeakerKey) -> SpeakerKey {
        var current = key
        var visited: Set<SpeakerKey> = [key]
        while let next = edits.speakerMerges[current], !visited.contains(next) {
            visited.insert(next)
            current = next
        }
        return current
    }

    public func defaultLabel(for key: SpeakerKey) -> String {
        if let n = numbering[key] { return "Speaker \(n)" }
        return "Speaker ?"
    }

    public func label(for key: SpeakerKey) -> String {
        let c = canonical(key)
        if let name = edits.speakerNames[c], !name.isEmpty { return name }
        return defaultLabel(for: c)
    }

    public var speakers: [SpeakerSummary] {
        var counts: [SpeakerKey: Int] = [:]
        for row in rows {
            if let s = row.speaker { counts[s, default: 0] += 1 }
        }
        var canonicalKeys: [SpeakerKey] = []
        for key in numbering.sorted(by: { $0.value < $1.value }).map(\.key) {
            let c = canonical(key)
            if !canonicalKeys.contains(c) { canonicalKeys.append(c) }
        }
        return canonicalKeys.map { key in
            let merged = edits.speakerMerges.keys
                .filter { $0 != key && canonical($0) == key }
                .sorted { (numbering[$0] ?? Int.max) < (numbering[$1] ?? Int.max) }
            return SpeakerSummary(
                key: key,
                label: label(for: key),
                defaultLabel: defaultLabel(for: key),
                sourceBadge: Self.sourceBadge(key.source),
                segmentCount: counts[key] ?? 0,
                isRenamed: !(edits.speakerNames[key] ?? "").isEmpty,
                mergedFrom: merged
            )
        }
    }

    // MARK: - Rows

    /// Visible rows: every derived segment except those the user deleted.
    public var rows: [MeetingRow] {
        segments.filter { !edits.deletedSegments.contains($0.id) }.map(row(for:))
    }

    public func row(for segment: TranscriptSegment) -> MeetingRow {
        let override = edits.textOverrides[segment.id]
        let reassigned = edits.segmentSpeaker[segment.id]
        var speaker: SpeakerKey? = nil
        let label: String
        var isOverlap = false
        var isUnknown = false
        if let reassigned {
            speaker = canonical(reassigned)
            label = self.label(for: reassigned)
        } else {
            switch segment.attribution {
            case .speaker(let key):
                speaker = canonical(key)
                label = self.label(for: key)
            case .overlap(let keys):
                isOverlap = true
                let names = keys.map { self.label(for: $0) }
                var unique: [String] = []
                for n in names where !unique.contains(n) { unique.append(n) }
                label = unique.isEmpty ? "Overlap" : "Overlap: " + unique.joined(separator: " & ")
            case .unknown:
                isUnknown = true
                label = "Unknown speaker"
            }
        }
        return MeetingRow(
            id: segment.id,
            source: segment.source,
            speaker: speaker,
            speakerLabel: label,
            sourceBadge: Self.sourceBadge(segment.source),
            start: segment.start,
            end: segment.end,
            text: override ?? segment.text,
            modelText: segment.text,
            isTextEdited: override != nil,
            isReassigned: reassigned != nil,
            isOverlap: isOverlap,
            isUnknown: isUnknown
        )
    }

    // MARK: - Edits

    public mutating func apply(_ operation: MeetingEditOperation) {
        switch operation {
        case .editText(let id, let text):
            guard let segment = segments.first(where: { $0.id == id }) else { return }
            if text == segment.text {
                edits.textOverrides[id] = nil
            } else {
                edits.textOverrides[id] = text
            }
        case .renameSpeaker(let key, let name):
            let c = canonical(key)
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == defaultLabel(for: c) {
                edits.speakerNames[c] = nil
            } else {
                edits.speakerNames[c] = trimmed
            }
        case .mergeSpeaker(let from, let into):
            let a = canonical(from)
            let b = canonical(into)
            guard a != b else { return }
            edits.speakerMerges[a] = b
        case .unmergeSpeaker(let key):
            edits.speakerMerges[key] = nil
        case .reassignSegment(let id, let target):
            guard let segment = segments.first(where: { $0.id == id }) else { return }
            if let target {
                if case .speaker(let original) = segment.attribution, original == target {
                    edits.segmentSpeaker[id] = nil
                } else {
                    edits.segmentSpeaker[id] = target
                }
            } else {
                edits.segmentSpeaker[id] = nil
            }
        case .deleteSegment(let id):
            guard segments.contains(where: { $0.id == id }) else { return }
            edits.deletedSegments.insert(id)
        case .restoreSegment(let id):
            edits.deletedSegments.remove(id)
        case .restoreAllSegments:
            let ids = Set(segments.map(\.id))
            edits.deletedSegments = edits.deletedSegments.filter { !ids.contains($0) }
        }
    }

    // MARK: - Numbering

    static func computeNumbering(derived: DerivedTranscript?, edits: MeetingEdits) -> [SpeakerKey: Int] {
        var numbering: [SpeakerKey: Int] = [:]
        var next = 1
        func assign(_ key: SpeakerKey) {
            if numbering[key] == nil {
                numbering[key] = next
                next += 1
            }
        }
        for segment in SegmentBuilder.merge(derived?.segments ?? []) {
            switch segment.attribution {
            case .speaker(let key): assign(key)
            case .overlap(let keys): keys.forEach(assign)
            case .unknown: break
            }
        }
        // Speakers that exist only through edits (rare) are numbered after model speakers.
        let extra = Set(edits.segmentSpeaker.values).union(edits.speakerMerges.values).union(edits.speakerMerges.keys)
        for key in extra.sorted(by: { ($0.source.rawValue, $0.slot) < ($1.source.rawValue, $1.slot) }) {
            assign(key)
        }
        return numbering
    }
}

/// Serializes edit operations for one meeting and persists `edits.json` after each one.
/// Never touches tracks or derived output.
public actor MeetingEditor {
    private let store: any MeetingStoring
    public let meeting: MeetingID
    private var model: MeetingDocumentModel?

    public init(store: any MeetingStoring, meeting: MeetingID) {
        self.store = store
        self.meeting = meeting
    }

    public func load() async throws -> MeetingDocumentModel {
        let loaded = MeetingDocumentModel(document: try await store.loadDocument(meeting))
        model = loaded
        return loaded
    }

    @discardableResult
    public func perform(_ operation: MeetingEditOperation) async throws -> MeetingDocumentModel {
        var current: MeetingDocumentModel
        if let model { current = model } else { current = try await load() }
        let before = current.edits
        current.apply(operation)
        if current.edits != before {
            try await store.saveEdits(current.edits, for: meeting)
        }
        model = current
        return current
    }
}

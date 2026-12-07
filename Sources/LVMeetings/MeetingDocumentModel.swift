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

    /// Changes which transcript text is visible (so generated notes/chapters may be stale).
    public var affectsTranscriptText: Bool {
        switch self {
        case .editText, .deleteSegment, .restoreSegment, .restoreAllSegments: return true
        case .renameSpeaker, .mergeSpeaker, .unmergeSpeaker, .reassignSegment: return false
        }
    }
}

/// Derived transcript + edits overlay. Pure value; `MeetingEditor` persists changes.
///
/// While a meeting is recording (or was interrupted before finalize) and only a rolling draft
/// exists, the model projects the draft (`isLiveDraft`): rows come from the rolling segments,
/// unattributed rows read "You" / "Them", and edit operations are ignored
/// (edits are keyed to finalized derived segments only). Once a `DerivedTranscript` is
/// published it always wins and the draft is no longer shown.
///
/// Default speaker names are "Speaker N", numbered by first appearance of the model's speaker in
/// the system track. Numbers are stable under merges and reassignment. The microphone is You.
public struct MeetingDocumentModel: Sendable, Equatable {
    public private(set) var header: MeetingHeader
    public let derived: DerivedTranscript?
    public private(set) var edits: MeetingEdits
    public let trackURLs: [CaptureSourceID: URL]
    /// Live rolling draft, shown only while no derived transcript exists.
    public private(set) var rolling: RollingTranscript?
    /// The meeting's `active.lock` is held (it is recording right now).
    public let isRecordingActive: Bool
    private let numbering: [SpeakerKey: Int]

    public init(header: MeetingHeader, derived: DerivedTranscript?, edits: MeetingEdits, trackURLs: [CaptureSourceID: URL] = [:], rolling: RollingTranscript? = nil, isRecordingActive: Bool = false) {
        self.header = header
        self.derived = derived
        self.edits = edits
        self.trackURLs = trackURLs
        self.rolling = rolling
        self.isRecordingActive = isRecordingActive
        self.numbering = Self.computeNumbering(derived: derived, edits: edits)
    }

    public init(document: MeetingDocument) {
        self.init(header: document.header, derived: document.derived, edits: document.edits, trackURLs: document.trackURLs, rolling: document.rolling, isRecordingActive: document.isRecordingActive)
    }

    /// Applies the changed suffix to an open live document. A full in-memory snapshot covers a
    /// newly opened editor or a missed revision.
    public mutating func applyRollingUpdate(_ update: RollingTranscriber.Update) {
        guard derived == nil, update.meetingID == header.id else { return }
        let next = update.transcript
        if let current = rolling, current.sessionID == next.sessionID {
            guard next.revision > current.revision else { return }
            if let delta = update.delta, delta.baseRevision == current.revision,
               delta.retainedCount >= 0, delta.retainedCount <= min(current.segments.count, next.segments.count) {
                var updated = next
                var segments = current.segments
                segments.replaceSubrange(delta.retainedCount..., with: next.segments.dropFirst(delta.retainedCount))
                updated.segments = segments
                rolling = updated
                return
            }
        }
        rolling = next
    }

    public mutating func applyLiveIntelligence(_ updated: MeetingHeader) {
        guard derived == nil, header.endedAt == nil, updated.id == header.id else { return }
        header.notes = updated.notes
        header.chapters = updated.chapters
    }

    public static func sourceBadge(_ source: CaptureSourceID) -> String {
        switch source {
        case .microphone: return "Mic"
        case .systemAudio: return "System"
        }
    }

    public var hasTranscript: Bool { derived != nil }
    public var saturatedSources: [CaptureSourceID] { derived?.saturatedSources.filter { $0 == .systemAudio } ?? [] }
    /// Finalized segments, or the live draft's settled segments before finalize.
    public var segments: [TranscriptSegment] { derived?.segments ?? rolling?.segments ?? [] }

    /// Only a provisional rolling draft is available (no finalized transcript yet).
    public var isLiveDraft: Bool { derived == nil && rolling != nil }
    /// The live draft has at least one settled segment.
    public var hasLiveTranscript: Bool { isLiveDraft && !(rolling?.segments.isEmpty ?? true) }
    /// Something readable exists: a finalized transcript or a non-empty live draft.
    public var hasAnyTranscript: Bool { hasTranscript || hasLiveTranscript }
    /// Seconds of meeting audio the shown transcript covers: the last visible row end when
    /// finalized, the draft's settled coverage while live.
    public var coveredSeconds: Double? { derived != nil ? rows.map(\.end).max() : rolling?.coveredSeconds }
    /// Non-fatal live transcription status (content-free), only while the draft is shown.
    public var rollingError: String? { isLiveDraft ? rolling?.errorMessage : nil }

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
            guard next.source == key.source else { break }
            current = next
        }
        return current
    }

    public func defaultLabel(for key: SpeakerKey) -> String {
        if key.source == .microphone { return "You" }
        if let n = numbering[key] { return "Speaker \(n)" }
        return "Speaker ?"
    }

    public func label(for key: SpeakerKey) -> String {
        if key.source == .microphone { return "You" }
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

    /// The visible, edited transcript, coalesced in timeline order.
    public var turns: [TranscriptTurn] {
        Self.turns(from: rows)
    }

    public static func turns(from rows: [MeetingRow]) -> [TranscriptTurn] {
        TranscriptTurnBuilder.build(rows.map(TranscriptTurn.init))
    }

    public var visibleTranscriptLines: [MeetingTranscriptLine] {
        turns.filter { !$0.text.isEmpty }.map(\.line)
    }

    /// Unsaved row-text drafts worth keeping across a reload: the row still exists and the
    /// draft differs from its current text.
    public func unsavedTextDrafts(_ drafts: [String: String]) -> [String: String] {
        guard !drafts.isEmpty else { return drafts }
        let texts = Dictionary(rows.map { ($0.id, $0.text) }, uniquingKeysWith: { first, _ in first })
        return drafts.filter { id, draft in texts[id].map { $0 != draft } ?? false }
    }

    /// Unsaved speaker-name drafts worth keeping across a reload: the speaker still exists and
    /// the draft differs from the name shown (empty when not renamed).
    public func unsavedNameDrafts(_ drafts: [SpeakerKey: String]) -> [SpeakerKey: String] {
        guard !drafts.isEmpty else { return drafts }
        let shown = Dictionary(speakers.map { ($0.key, $0.isRenamed ? $0.label : "") }, uniquingKeysWith: { first, _ in first })
        return drafts.filter { key, draft in shown[key].map { $0 != draft } ?? false }
    }

    public func row(for segment: TranscriptSegment) -> MeetingRow {
        let override = edits.textOverrides[segment.id]
        let reassigned = edits.segmentSpeaker[segment.id]
        var speaker: SpeakerKey? = nil
        let label: String
        var isOverlap = false
        var isUnknown = false
        if segment.source == .microphone {
            label = "You"
        } else if let reassigned, reassigned.source == .systemAudio {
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
                label = "Them"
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
            isReassigned: segment.source == .systemAudio && reassigned?.source == .systemAudio,
            isOverlap: isOverlap,
            isUnknown: isUnknown
        )
    }

    // MARK: - Edits

    public mutating func apply(_ operation: MeetingEditOperation) {
        // The live draft is read-only: its segment ids are not stable across finalize.
        guard !isLiveDraft else { return }
        switch operation {
        case .editText(let id, let text):
            guard let segment = segments.first(where: { $0.id == id }) else { return }
            if text == segment.text {
                edits.textOverrides[id] = nil
            } else {
                edits.textOverrides[id] = text
            }
        case .renameSpeaker(let key, let name):
            guard key.source == .systemAudio else { return }
            let c = canonical(key)
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == defaultLabel(for: c) {
                edits.speakerNames[c] = nil
            } else {
                edits.speakerNames[c] = trimmed
            }
        case .mergeSpeaker(let from, let into):
            guard from.source == .systemAudio, into.source == .systemAudio else { return }
            let a = canonical(from)
            let b = canonical(into)
            guard a != b else { return }
            edits.speakerMerges[a] = b
        case .unmergeSpeaker(let key):
            edits.speakerMerges[key] = nil
        case .reassignSegment(let id, let target):
            guard let segment = segments.first(where: { $0.id == id }), segment.source == .systemAudio else { return }
            if let target {
                guard target.source == .systemAudio else { return }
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
            if key.source == .systemAudio, numbering[key] == nil {
                numbering[key] = next
                next += 1
            }
        }
        for segment in SegmentBuilder.merge(derived?.segments ?? []) where segment.source == .systemAudio {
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
///
/// Race safety (actor reentrancy): `perform` applies the operation to the in-memory model and
/// stores it *before* its first suspension, so two rapid edits always build on each other. Disk
/// writes go through one chained save queue, so they land in call order and the last write is
/// always the newest edits. `load` waits for queued saves and keeps the in-memory edits when an
/// edit raced the read, so a reload can never resurrect older edits.
public actor MeetingEditor {
    private let store: any MeetingStoring
    public let meeting: MeetingID
    private var model: MeetingDocumentModel?
    /// Tail of the save queue; each save waits for the previous one.
    private var saveTail: Task<Void, Never>?
    /// Bumped on every in-memory edit change.
    private var editRevision = 0

    public init(store: any MeetingStoring, meeting: MeetingID) {
        self.store = store
        self.meeting = meeting
    }

    /// Re-reads header and derived output from disk. Edits made through this editor stay
    /// authoritative: queued saves finish first, and an edit made during the read is kept.
    public func load() async throws -> MeetingDocumentModel {
        // Captured before waiting: an edit that lands while we wait for a queued save is newer
        // than anything that read can return, so it must keep the in-memory edits.
        let revision = editRevision
        await saveTail?.value
        let document = try await store.loadDocument(meeting)
        let loaded: MeetingDocumentModel
        if let model, revision != editRevision {
            loaded = MeetingDocumentModel(header: document.header, derived: document.derived, edits: model.edits, trackURLs: document.trackURLs, rolling: document.rolling, isRecordingActive: document.isRecordingActive)
        } else {
            loaded = MeetingDocumentModel(document: document)
        }
        model = loaded
        return loaded
    }

    @discardableResult
    public func perform(_ operation: MeetingEditOperation) async throws -> MeetingDocumentModel {
        if model == nil {
            let document = try await store.loadDocument(meeting)
            // Another call may have loaded (and edited) while this one was suspended.
            if model == nil { model = MeetingDocumentModel(document: document) }
        }
        guard var current = model else { throw StorageError.notFound("meeting") }
        let before = current.edits
        current.apply(operation)
        // Commit in memory before any suspension so a concurrent perform sees this edit.
        model = current
        guard current.edits != before else { return current }
        editRevision += 1
        try await enqueueSave(current.edits)
        return current
    }

    /// Chains a write after every earlier one, then waits for it.
    private func enqueueSave(_ edits: MeetingEdits) async throws {
        let previous = saveTail
        let store = self.store
        let meeting = self.meeting
        let write = Task<Void, any Error> {
            await previous?.value
            try await store.saveEdits(edits, for: meeting)
        }
        saveTail = Task { _ = await write.result }
        try await write.value
    }
}

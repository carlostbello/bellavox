import Foundation
import LVCore
import os

/// File-backed `MeetingStoring` (layout in `AppPaths`).
///
/// Invariants:
/// - `publishDerived` writes only under `derived/<runID>/` and the `current` pointer. It never
///   touches `tracks/` or `edits.json`.
/// - `current` is switched (atomic rename) only after the run's transcript is durably written.
///   A failed or cancelled publish (checked via `Task.isCancelled` right before the switch)
///   removes its own run directory and leaves the previous `current` intact.
/// - After a successful switch, older runs are pruned, keeping the new run and the one it replaced.
/// - The `current` pointer is parsed as a UUID before use, so it can never name a path outside
///   `derived/`.
public actor FileMeetingStore: MeetingStoring {
    public let paths: AppPaths

    public init(paths: AppPaths) {
        self.paths = paths
    }

    // MARK: - Header

    public func create(_ header: MeetingHeader) async throws {
        let dir = paths.meetingDirectory(header.id)
        let headerFile = paths.meetingHeaderFile(header.id)
        if FileManager.default.fileExists(atPath: headerFile.path) {
            throw StorageError.ioFailure("meeting already exists")
        }
        try AtomicFile.ensureDirectory(paths.meetingsDirectory)
        try AtomicFile.ensureDirectory(dir)
        try AtomicFile.ensureDirectory(paths.tracksDirectory(header.id))
        try AtomicFile.ensureDirectory(paths.derivedDirectory(header.id))
        try AtomicFile.writeVersioned(header, schemaVersion: MeetingHeader.schemaVersion, to: headerFile)
    }

    public func updateHeader(_ header: MeetingHeader) async throws {
        let headerFile = paths.meetingHeaderFile(header.id)
        guard FileManager.default.fileExists(atPath: headerFile.path) else {
            throw StorageError.notFound("meeting")
        }
        try AtomicFile.writeVersioned(header, schemaVersion: MeetingHeader.schemaVersion, to: headerFile)
        removeLegacySidecars(header.id)
    }

    /// Once a header has been saved it is the only source of truth for notes and chapters:
    /// callers save headers they loaded (with any sidecar content already folded in by
    /// `loadHeader`), so the sidecars are migrated and are deleted. Otherwise clearing
    /// `notes` / `chapters` (e.g. after the user deleted transcript text) would let the old
    /// sidecar resurrect them on the next load. Untouched pre-header meetings keep the fallback.
    private func removeLegacySidecars(_ id: MeetingID) {
        let dir = paths.meetingDirectory(id)
        for name in [Self.legacyNotesFileName, Self.legacyChaptersFileName] {
            let url = dir.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                LVLog.storage.error("legacy meeting sidecar could not be removed")
            }
        }
    }

    /// The stored header, with legacy sidecars (`notes.md`, `chapters.json`, written before notes
    /// and chapters moved onto the header) filling `notes` / `chapters` only when the header's own
    /// field is nil. Populated header fields always win; an unreadable sidecar is ignored.
    func loadHeader(_ id: MeetingID) throws -> MeetingHeader {
        var header = try AtomicFile.readVersioned(MeetingHeader.self, schemaVersion: MeetingHeader.schemaVersion, from: paths.meetingHeaderFile(id))
        if header.notes == nil { header.notes = legacyNotes(id, header: header) }
        if header.chapters == nil { header.chapters = legacyChapters(id, header: header) }
        return header
    }

    // MARK: - Legacy sidecars (read-only)

    static let legacyNotesFileName = "notes.md"
    static let legacyChaptersFileName = "chapters.json"
    static let legacyChaptersSchemaVersion = 1

    /// Pre-header chapter record (`{title, start, end?, summary?}`).
    struct LegacyChapter: Decodable {
        var title: String
        var start: Double
        var end: Double?
        var summary: String?
    }

    /// `notes.md` as final notes: a leading `# Heading` line becomes the title (else the meeting
    /// title) and the remaining text the summary. Nil when absent, unreadable or blank.
    func legacyNotes(_ id: MeetingID, header: MeetingHeader) -> MeetingNotes? {
        let url = paths.meetingDirectory(id).appendingPathComponent(Self.legacyNotesFileName)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? AtomicFile.read(url),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return Self.parseLegacyNotes(text, fallbackTitle: header.title, generatedAt: Self.modificationDate(url) ?? header.endedAt ?? header.createdAt)
    }

    static func parseLegacyNotes(_ text: String, fallbackTitle: String, generatedAt: Date) -> MeetingNotes? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var lines = trimmed.components(separatedBy: .newlines)
        var title = fallbackTitle
        if let first = lines.first, first.hasPrefix("#") {
            let heading = first.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
            if !heading.isEmpty {
                title = heading
                lines.removeFirst()
            }
        }
        let summary = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return MeetingNotes(title: title, summary: summary, generatedAt: generatedAt, isProvisional: false)
    }

    /// `chapters.json` (versioned envelope; legacy `{title, start, end?}` records or current
    /// `MeetingChapter`s), sorted by start. A legacy chapter without an end closes at the next
    /// chapter's start, or the meeting's end for the last one. Nil when absent or unreadable.
    func legacyChapters(_ id: MeetingID, header: MeetingHeader) -> [MeetingChapter]? {
        let url = paths.meetingDirectory(id).appendingPathComponent(Self.legacyChaptersFileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        if let current = try? AtomicFile.readVersioned([MeetingChapter].self, schemaVersion: Self.legacyChaptersSchemaVersion, from: url) {
            return current.sorted { $0.startSeconds < $1.startSeconds }
        }
        guard let legacy = try? AtomicFile.readVersioned([LegacyChapter].self, schemaVersion: Self.legacyChaptersSchemaVersion, from: url) else {
            return nil
        }
        let sorted = legacy.sorted { $0.start < $1.start }
        let meetingEnd = header.endedAt.map { $0.timeIntervalSince(header.createdAt) }
        return sorted.enumerated().map { index, chapter in
            let next = index + 1 < sorted.count ? sorted[index + 1].start : nil
            let end = max(chapter.end ?? next ?? meetingEnd ?? chapter.start, chapter.start)
            return MeetingChapter(id: MeetingChapter.stableID(startSeconds: chapter.start), title: chapter.title,
                                  startSeconds: chapter.start, endSeconds: end, summary: chapter.summary)
        }
    }

    private static func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    // MARK: - Tracks

    public func trackWriter(_ id: MeetingID, source: CaptureSourceID, origin: HostTime) async throws -> any TrackWriting {
        guard FileManager.default.fileExists(atPath: paths.meetingHeaderFile(id).path) else {
            throw StorageError.notFound("meeting")
        }
        return try CAFTrackWriter(url: paths.trackFile(id, source: source), source: source, origin: origin)
    }

    public func readTrack(_ id: MeetingID, source: CaptureSourceID) async throws -> [Float] {
        let url = paths.trackFile(id, source: source)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw StorageError.notFound("track \(source.rawValue)")
        }
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw StorageError.ioFailure("track not readable")
        }
        return try CAFFormat.decode(data)
    }

    public func readTrack(_ id: MeetingID, source: CaptureSourceID, frames: Range<Int>) async throws -> [Float] {
        let url = paths.trackFile(id, source: source)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw StorageError.notFound("track \(source.rawValue)")
        }
        return try CAFTrackReader(url: url).read(frames: frames)
    }

    // MARK: - Derived output

    public func publishDerived(_ transcript: DerivedTranscript, for id: MeetingID) async throws {
        guard FileManager.default.fileExists(atPath: paths.meetingHeaderFile(id).path) else {
            throw StorageError.notFound("meeting")
        }
        let previous = currentRunID(id)
        if previous == transcript.runID {
            throw StorageError.ioFailure("run already published")
        }
        let runDir = paths.derivedRunDirectory(id, runID: transcript.runID)
        do {
            try AtomicFile.ensureDirectory(paths.derivedDirectory(id))
            try AtomicFile.ensureDirectory(runDir)
            try AtomicFile.writeVersioned(transcript, schemaVersion: DerivedTranscript.schemaVersion, to: runDir.appendingPathComponent("transcript.json"))
            try Task.checkCancellation()
            try AtomicFile.write(Data(transcript.runID.uuidString.utf8), to: paths.currentPointerFile(id))
        } catch {
            try? FileManager.default.removeItem(at: runDir)
            throw error
        }
        pruneRuns(id, keep: [transcript.runID, previous].compactMap { $0 })
    }

    /// The published run, or nil when there is none or the pointer is invalid.
    public func currentRunID(_ id: MeetingID) -> UUID? {
        guard let data = try? AtomicFile.read(paths.currentPointerFile(id)),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return UUID(uuidString: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func pruneRuns(_ id: MeetingID, keep: [UUID]) {
        let fm = FileManager.default
        let derived = paths.derivedDirectory(id)
        guard let names = try? fm.contentsOfDirectory(atPath: derived.path) else { return }
        let keepNames = Set(keep.map(\.uuidString))
        for name in names where !keepNames.contains(name) {
            // Only remove run directories this store created (UUID names).
            guard UUID(uuidString: name) != nil else { continue }
            try? fm.removeItem(at: derived.appendingPathComponent(name, isDirectory: true))
        }
    }

    func loadDerived(_ id: MeetingID) throws -> DerivedTranscript? {
        guard let run = currentRunID(id) else { return nil }
        let file = paths.derivedRunDirectory(id, runID: run).appendingPathComponent("transcript.json")
        return try AtomicFile.readVersioned(DerivedTranscript.self, schemaVersion: DerivedTranscript.schemaVersion, from: file)
    }

    // MARK: - Edits

    public func saveEdits(_ edits: MeetingEdits, for id: MeetingID) async throws {
        guard FileManager.default.fileExists(atPath: paths.meetingHeaderFile(id).path) else {
            throw StorageError.notFound("meeting")
        }
        try AtomicFile.writeVersioned(edits, schemaVersion: MeetingEdits.schemaVersion, to: paths.editsFile(id))
    }

    func loadEdits(_ id: MeetingID) throws -> MeetingEdits {
        let url = paths.editsFile(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return MeetingEdits() }
        return try AtomicFile.readVersioned(MeetingEdits.self, schemaVersion: MeetingEdits.schemaVersion, from: url)
    }

    // MARK: - Documents

    public func loadDocument(_ id: MeetingID) async throws -> MeetingDocument {
        let header = try loadHeader(id)
        let derived = try loadDerived(id)
        let edits = try loadEdits(id)
        var tracks: [CaptureSourceID: URL] = [:]
        for source in CaptureSourceID.allCases {
            let url = paths.trackFile(id, source: source)
            if FileManager.default.fileExists(atPath: url.path) { tracks[source] = url }
        }
        return MeetingDocument(header: header, derived: derived, edits: edits, trackURLs: tracks)
    }

    /// Headers of all readable meetings, newest first. Unreadable or newer-schema meetings are skipped.
    public func list() async throws -> [MeetingHeader] {
        var headers: [MeetingHeader] = []
        for id in meetingIDs() {
            if let header = try? loadHeader(id) { headers.append(header) }
        }
        return headers.sorted { $0.createdAt > $1.createdAt }
    }

    func meetingIDs() -> [MeetingID] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: paths.meetingsDirectory.path) else { return [] }
        return names.compactMap { UUID(uuidString: $0).map { MeetingID($0) } }
    }

    // MARK: - Deletion

    /// Removes the meeting directory (tracks included). Idempotent.
    public func delete(_ id: MeetingID) async throws {
        let dir = paths.meetingDirectory(id)
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        do {
            try FileManager.default.removeItem(at: dir)
        } catch {
            throw StorageError.ioFailure("delete meeting failed")
        }
    }

    /// Deletes meetings whose `endedAt` (or `createdAt` if never ended) is before `cutoff`.
    /// Meetings with an unreadable header are left alone.
    public func purge(olderThan cutoff: Date) async throws {
        for id in meetingIDs() {
            guard let header = try? loadHeader(id) else { continue }
            let reference = header.endedAt ?? header.createdAt
            if reference < cutoff { try await delete(id) }
        }
    }
}

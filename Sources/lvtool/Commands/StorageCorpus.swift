// Read-only adapter from the on-disk Local Voice store to the search / MCP corpus.
// Never creates, writes or deletes anything under the data root.

import Foundation
import LVCore
import LVMeetings
import LVStorage

/// Data root: `--root <dir>`, else `$LV_DATA_DIR`, else `~/Library/Application Support/LocalVoice`.
func resolveAppPaths(_ args: [String]) -> AppPaths {
    if let root = argValue(args, "--root") { return AppPaths(root: URL(fileURLWithPath: root, isDirectory: true)) }
    if let root = ProcessInfo.processInfo.environment["LV_DATA_DIR"], !root.isEmpty {
        return AppPaths(root: URL(fileURLWithPath: root, isDirectory: true))
    }
    return .default
}

struct StorageCorpus: MeetingCorpusProviding {
    let paths: AppPaths
    let store: FileMeetingStore
    let history: JSONHistoryStore

    init(paths: AppPaths) {
        self.paths = paths
        store = FileMeetingStore(paths: paths)
        history = JSONHistoryStore(paths: paths)
    }

    func meetings() async throws -> [MeetingRecord] {
        var records: [MeetingRecord] = []
        for header in try await store.list() {
            // A meeting that cannot be read is skipped rather than failing the whole listing.
            if let record = try? await record(header.id) { records.append(record) }
        }
        return records
    }

    func meeting(_ id: MeetingID) async throws -> MeetingRecord? {
        guard FileManager.default.fileExists(atPath: paths.meetingHeaderFile(id).path) else { return nil }
        return try await record(id)
    }

    func history() async throws -> [DictationEntry] {
        try await history.all()
    }

    /// One meeting projected for search / MCP / CLI. `MeetingDocumentModel.rows` already picks
    /// the right transcript: the finalized derived run with the user's edits applied, or, before
    /// finalize, the rolling live draft (unattributed rows read "You" / "Them").
    /// `MeetingRecord(document:segments:)` then stamps the matching live/final metadata
    /// (`transcriptState`, `inProgress`, `coveredSeconds`, `generation`, `revision`, rewrite
    /// markers, `rollingError`).
    func record(_ id: MeetingID) async throws -> MeetingRecord {
        let document = try await store.loadDocument(id)
        let model = MeetingDocumentModel(document: document)
        let segments = model.rows.map { row in
            MeetingRecord.Segment(id: row.id, start: row.start, end: row.end, speaker: row.speakerLabel,
                                  source: row.source.rawValue, text: row.text, speakerKey: row.speaker)
        }
        // Notes and chapters come from the header: the same fields the app UI reads.
        return MeetingRecord(document: document, segments: segments)
    }

    // MARK: - Meeting selectors

    /// Outcome of resolving a user-typed meeting selector.
    enum Resolution: Sendable, Equatable {
        case found(MeetingID)
        /// More than one meeting starts with the prefix (newest first).
        case ambiguous([MeetingID])
        case notFound
        /// Not `latest`, a UUID, or a hex/UUID prefix of at least `minPrefixLength` characters.
        case invalid
    }

    static let minPrefixLength = 6

    /// Resolves `latest` (newest meeting by `createdAt`, in-progress meetings included), a full
    /// meeting UUID (optionally as `localvoice-meeting://<uuid>`), or a unique case-insensitive
    /// prefix of at least six UUID characters. Reads headers only; never writes.
    func resolveMeetingID(_ selector: String) async throws -> Resolution {
        var text = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased() == "latest" {
            // `list()` is newest first.
            return try await store.list().first.map { .found($0.id) } ?? .notFound
        }
        if text.lowercased().hasPrefix(MCPServer.resourceScheme) { text = String(text.dropFirst(MCPServer.resourceScheme.count)) }
        if let uuid = UUID(uuidString: text) {
            let id = MeetingID(uuid)
            return FileManager.default.fileExists(atPath: paths.meetingHeaderFile(id).path) ? .found(id) : .notFound
        }
        let prefix = text.lowercased()
        guard prefix.count >= Self.minPrefixLength, prefix.count < 36,
              prefix.allSatisfy({ $0.isASCII && ($0.isHexDigit || $0 == "-") }) else { return .invalid }
        let matches = try await store.list().map(\.id).filter { $0.description.lowercased().hasPrefix(prefix) }
        switch matches.count {
        case 0: return .notFound
        case 1: return .found(matches[0])
        default: return .ambiguous(matches)
        }
    }
}

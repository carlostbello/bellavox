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

    func record(_ id: MeetingID) async throws -> MeetingRecord {
        let document = try await store.loadDocument(id)
        let model = MeetingDocumentModel(document: document)
        let notes = try? await store.loadNotes(id)
        let chapters = (try? await store.loadChapters(id)) ?? []
        let segments = model.rows.map { row in
            MeetingRecord.Segment(id: row.id, start: row.start, end: row.end, speaker: row.speakerLabel,
                                  source: row.source.rawValue, text: row.text)
        }
        return MeetingRecord(id: document.header.id, title: document.header.title, createdAt: document.header.createdAt,
                             endedAt: document.header.endedAt, notes: notes ?? nil, chapters: chapters, segments: segments)
    }
}

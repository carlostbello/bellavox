import Foundation
import LVCore

/// Settings and dictionary as versioned JSON envelopes under `Config/`.
///
/// Loads never throw: a missing, corrupt or newer-schema file yields defaults. A newer-schema
/// file is never overwritten implicitly; `saveSettings` replaces it only when called explicitly.
public actor JSONSettingsStore: SettingsStoring {
    public static let dictionarySchemaVersion = 1
    public let paths: AppPaths

    public init(paths: AppPaths) {
        self.paths = paths
    }

    public func loadSettings() async -> AppSettings {
        (try? AtomicFile.readVersioned(AppSettings.self, schemaVersion: AppSettings.schemaVersion, from: paths.settingsFile)) ?? AppSettings()
    }

    public func saveSettings(_ settings: AppSettings) async throws {
        try AtomicFile.writeVersioned(settings, schemaVersion: AppSettings.schemaVersion, to: paths.settingsFile)
    }

    public func loadDictionary() async -> [DictionaryEntry] {
        (try? AtomicFile.readVersioned([DictionaryEntry].self, schemaVersion: Self.dictionarySchemaVersion, from: paths.dictionaryFile)) ?? []
    }

    public func saveDictionary(_ entries: [DictionaryEntry]) async throws {
        try AtomicFile.writeVersioned(entries, schemaVersion: Self.dictionarySchemaVersion, to: paths.dictionaryFile)
    }
}

/// Bounded dictation history: `History/history.json` = `{ "schemaVersion": 1, "items": [...] }`,
/// oldest first. Every operation re-reads the file (no cache), so several instances over the
/// same `AppPaths` (e.g. the app and `RetentionManager`) stay coherent.
///
/// A file with a different `schemaVersion` makes every operation throw
/// `StorageError.unsupportedSchema`; it is never overwritten (except by `deleteAll`).
public actor JSONHistoryStore: HistoryStoring {
    public static let schemaVersion = 1
    public static let defaultMaxEntries = 500

    public let paths: AppPaths
    public let maxEntries: Int

    public init(paths: AppPaths, maxEntries: Int = JSONHistoryStore.defaultMaxEntries) {
        self.paths = paths
        self.maxEntries = max(1, maxEntries)
    }

    struct Envelope: Codable {
        let schemaVersion: Int
        let items: [DictationEntry]
    }

    func loadItems() throws -> [DictationEntry] {
        let url = paths.historyFile
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try AtomicFile.read(url)
        try AtomicFile.checkSchema(data, expected: Self.schemaVersion, name: url.lastPathComponent)
        do {
            return try AtomicFile.makeDecoder().decode(Envelope.self, from: data).items
        } catch {
            throw StorageError.corrupt("decode failed: \(url.lastPathComponent)")
        }
    }

    func storeItems(_ items: [DictationEntry]) throws {
        let bounded = items.count > maxEntries ? Array(items.suffix(maxEntries)) : items
        try AtomicFile.writeJSON(Envelope(schemaVersion: Self.schemaVersion, items: bounded), to: paths.historyFile)
        removeRecordings(except: Set(bounded.map(\.id)))
    }

    private func removeRecordings(except kept: Set<UUID>) {
        let files = (try? FileManager.default.contentsOfDirectory(at: paths.dictationRecordingsDirectory,
                                                                   includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "caf" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  !kept.contains(id) else { continue }
            do { try FileManager.default.removeItem(at: file) }
            catch { LVLog.storage.error("dictation recording deletion failed") }
        }
    }

    public func append(_ entry: DictationEntry) async throws {
        var items = try loadItems()
        items.append(entry)
        try storeItems(items)
    }

    public func append(_ entry: DictationEntry, audio: AudioSpan) async throws {
        var items = try loadItems()
        items.append(entry)
        let url = paths.dictationRecordingFile(entry.id)
        var data = CAFFormat.header()
        data.append(CAFFormat.encode(audio.samples))
        do { try AtomicFile.write(data, to: url) }
        catch { LVLog.storage.error("dictation recording write failed") }
        do { try storeItems(items) }
        catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    public func recordingURL(for id: UUID) async -> URL? {
        let url = paths.dictationRecordingFile(id)
        guard FileManager.default.fileExists(atPath: url.path),
              (try? loadItems().contains { $0.id == id }) == true else { return nil }
        return url
    }

    public func last() async throws -> DictationEntry? {
        try loadItems().last
    }

    /// Newest first.
    public func recent(limit: Int) async throws -> [DictationEntry] {
        guard limit > 0 else { return [] }
        return Array(try loadItems().suffix(limit).reversed())
    }

    public func all() async throws -> [DictationEntry] {
        try loadItems()
    }

    public func delete(_ id: UUID) async throws {
        let items = try loadItems()
        let kept = items.filter { $0.id != id }
        if kept.count != items.count { try storeItems(kept) }
    }

    public func purge(olderThan cutoff: Date) async throws {
        let items = try loadItems()
        let kept = items.filter { $0.createdAt >= cutoff }
        if kept.count != items.count { try storeItems(kept) }
    }

    public func deleteAll() async throws {
        let url = paths.historyFile
        do {
            let files = FileManager.default
            if files.fileExists(atPath: paths.dictationRecordingsDirectory.path) {
                try files.removeItem(at: paths.dictationRecordingsDirectory)
            }
            if files.fileExists(atPath: url.path) { try files.removeItem(at: url) }
        } catch {
            throw StorageError.ioFailure("delete history failed")
        }
    }
}

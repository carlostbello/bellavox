import Foundation
import LVCore
@testable import LVStorage
import Testing

@Suite("Atomic file and JSON stores")
struct AtomicFileTests {
    @Test func writeReplacesAtomicallyWithPrivatePermissions() throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let url = root.url.appendingPathComponent("sub/dir/file.json")
        try AtomicFile.write(Data("one".utf8), to: url)
        try AtomicFile.write(Data("two".utf8), to: url)
        #expect(try Data(contentsOf: url) == Data("two".utf8))
        #expect(posixPermissions(url) == 0o600)
        #expect(posixPermissions(url.deletingLastPathComponent()) == 0o700)
        // No temp files left beside it.
        let names = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(names == ["file.json"])
    }

    @Test func failureBeforeRenameKeepsPreviousFileAndRemovesTemp() throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let url = root.url.appendingPathComponent("settings.json")
        try AtomicFile.write(Data("old".utf8), to: url)
        struct Crash: Error {}
        #expect(throws: Crash.self) {
            try AtomicFile.write(Data("new".utf8), to: url, beforeRename: { throw Crash() })
        }
        #expect(try Data(contentsOf: url) == Data("old".utf8))
        let names = try FileManager.default.contentsOfDirectory(atPath: root.url.path).filter { $0.contains(".tmp.") }
        #expect(names.isEmpty)
    }

    @Test func writeUnderRegularFileFails() throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let blocker = root.url.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        #expect(thrownStorageError { try AtomicFile.write(Data("new".utf8), to: blocker.appendingPathComponent("x.json")) } != nil)
    }

    @Test func versionedRoundTripAndSchemaMismatch() throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let url = root.url.appendingPathComponent("v.json")
        try AtomicFile.writeVersioned(["a", "b"], schemaVersion: 1, to: url)
        #expect(try AtomicFile.readVersioned([String].self, schemaVersion: 1, from: url) == ["a", "b"])
        #expect(thrownStorageError { _ = try AtomicFile.readVersioned([String].self, schemaVersion: 2, from: url) }
                == StorageError.unsupportedSchema(found: 1, expected: 2))
        #expect(thrownStorageError { _ = try AtomicFile.readVersioned([String].self, schemaVersion: 1, from: root.url.appendingPathComponent("missing.json")) }
                == StorageError.notFound("missing.json"))
        try AtomicFile.write(Data("{\"payload\": 1}".utf8), to: url)
        guard case .corrupt? = thrownStorageError({ _ = try AtomicFile.readVersioned([String].self, schemaVersion: 1, from: url) }) else {
            Issue.record("expected corrupt"); return
        }
    }

    @Test func settingsRoundTripAndDefaults() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = JSONSettingsStore(paths: root.paths)
        #expect(await store.loadSettings() == AppSettings())
        var settings = AppSettings()
        settings.historyRetentionDays = 7
        settings.hotkey.trigger = .rightCommand
        settings.copyShortcut = CopyShortcutConfiguration(isEnabled: false, keyCode: 0x05, modifiers: [.control, .option, .shift])
        try await store.saveSettings(settings)
        #expect(await JSONSettingsStore(paths: root.paths).loadSettings() == settings)
        #expect(posixPermissions(root.paths.settingsFile) == 0o600)

        // Upgrade from a pre-shortcut settings envelope preserves existing values and defaults copyShortcut to ⌃⌥D.
        let legacyEnvelope = """
        {"schemaVersion":1,"payload":{"restoreClipboard":false,"historyRetentionDays":21,"onboardingCompleted":true,"accessibilityEnhancedMode":false}}
        """
        try AtomicFile.write(Data(legacyEnvelope.utf8), to: root.paths.settingsFile)
        let upgraded = await JSONSettingsStore(paths: root.paths).loadSettings()
        #expect(!upgraded.restoreClipboard)
        #expect(upgraded.historyRetentionDays == 21)
        #expect(upgraded.onboardingCompleted)
        #expect(!upgraded.accessibilityEnhancedMode)
        #expect(upgraded.copyShortcut == CopyShortcutConfiguration())

        let dict = [DictionaryEntry(heard: "lv", replacement: "Local Voice")]
        try await store.saveDictionary(dict)
        #expect(await store.loadDictionary() == dict)
    }

    @Test func settingsWithNewerSchemaFallBackToDefaults() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        try AtomicFile.write(Data("{\"schemaVersion\": 99, \"payload\": {}}".utf8), to: root.paths.settingsFile)
        let store = JSONSettingsStore(paths: root.paths)
        #expect(await store.loadSettings() == AppSettings())
    }

    @Test func historyIsBoundedOrderedAndVersioned() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = JSONHistoryStore(paths: root.paths, maxEntries: 3)
        var ids: [UUID] = []
        for i in 0..<5 {
            let e = DictationEntry(createdAt: Date(timeIntervalSince1970: Double(i)), rawText: "r\(i)", finalText: "f\(i)",
                                   cleanupApplied: false, outcome: "pasted", durationSeconds: 1)
            ids.append(e.id)
            try await store.append(e)
        }
        let recent = try await store.recent(limit: 10)
        #expect(recent.map(\.id) == [ids[4], ids[3], ids[2]])
        #expect(try await store.last()?.id == ids[4])

        try await store.delete(ids[3])
        #expect(try await store.recent(limit: 10).map(\.id) == [ids[4], ids[2]])

        try await store.purge(olderThan: Date(timeIntervalSince1970: 3))
        #expect(try await store.recent(limit: 10).map(\.id) == [ids[4]])

        // Envelope shape on disk.
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: root.paths.historyFile)) as? [String: Any]
        #expect(json?["schemaVersion"] as? Int == 1)
        #expect((json?["items"] as? [Any])?.count == 1)

        try await store.deleteAll()
        #expect(try await store.last() == nil)
    }

    @Test func retentionAndClearRemoveTheCorrespondingRecordings() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = JSONHistoryStore(paths: root.paths)
        let manager = RetentionManager(paths: root.paths, history: store)
        let now = Date(timeIntervalSince1970: 100_000)
        let cutoff = now.addingTimeInterval(-86_400)
        let expired = DictationEntry(createdAt: cutoff.addingTimeInterval(-1), rawText: "old", finalText: "old",
                                     cleanupApplied: false, outcome: "pasted", durationSeconds: 1)
        let retained = DictationEntry(createdAt: cutoff, rawText: "kept", finalText: "kept",
                                      cleanupApplied: false, outcome: "pasted", durationSeconds: 1)
        let audio = AudioSpan(samples: [0, 0.125, -0.125], start: HostTime(nanos: 0))
        try await store.append(expired, audio: audio)
        try await store.append(retained, audio: audio)

        try await manager.applyDictationRetention(days: DictationRetention.off, now: now)
        #expect(try await store.recent(limit: 2).count == 2)
        try await manager.applyDictationRetention(days: 1, now: now)
        #expect(try await store.recent(limit: 2).map(\.id) == [retained.id])
        #expect(!FileManager.default.fileExists(atPath: root.paths.dictationRecordingFile(expired.id).path))
        let file = try #require(await store.recordingURL(for: retained.id))
        #expect(posixPermissions(file) == 0o600)
        #expect(try CAFFormat.decode(Data(contentsOf: file)).count == audio.samples.count)

        try await store.deleteAll()
        #expect(try await store.recent(limit: 2).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.paths.dictationRecordingsDirectory.path))
    }

    @Test func historyRefusesNewerSchema() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        try AtomicFile.write(Data("{\"schemaVersion\": 2, \"items\": []}".utf8), to: root.paths.historyFile)
        let store = JSONHistoryStore(paths: root.paths)
        let entry = DictationEntry(rawText: "a", finalText: "a", cleanupApplied: false, outcome: "pasted", durationSeconds: 1)
        let err = await thrownStorageErrorAsync { try await store.append(entry) }
        #expect(err == StorageError.unsupportedSchema(found: 2, expected: 1))
        // The newer file was not overwritten.
        #expect(try Data(contentsOf: root.paths.historyFile) == Data("{\"schemaVersion\": 2, \"items\": []}".utf8))
    }
}

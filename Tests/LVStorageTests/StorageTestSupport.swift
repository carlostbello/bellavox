import Foundation
import LVCore
@testable import LVStorage

/// A throwaway Application Support root.
struct TempRoot {
    let url: URL
    let paths: AppPaths

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("lv-storage-\(UUID().uuidString)", isDirectory: true)
        paths = AppPaths(root: url)
        try paths.prepare()
    }

    func cleanup() { try? FileManager.default.removeItem(at: url) }
}

func posixPermissions(_ url: URL) -> Int? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions].flatMap { ($0 as? NSNumber)?.intValue }
}

func thrownStorageError(_ body: () throws -> Void) -> StorageError? {
    do {
        try body()
        return nil
    } catch let error as StorageError {
        return error
    } catch {
        return .ioFailure("non-storage error")
    }
}

func thrownStorageErrorAsync(_ body: () async throws -> Void) async -> StorageError? {
    do {
        try await body()
        return nil
    } catch let error as StorageError {
        return error
    } catch {
        return .ioFailure("non-storage error")
    }
}

func sampleTranscript(runID: UUID = UUID(), text: String = "hello") -> DerivedTranscript {
    let segment = TranscriptSegment(id: "microphone-0", source: .microphone,
                                    attribution: .speaker(SpeakerKey(source: .microphone, slot: 0)),
                                    start: 0, end: 1, text: text,
                                    words: [TimedWord(text: text, start: 0, end: 1, confidence: 0.9)])
    return DerivedTranscript(runID: runID, createdAt: wholeSecondNow(), asrModel: ModelDescriptor(kind: .asr, assetSetId: "t", componentId: "asr", revision: "r"),
                             diarizerModel: nil, segments: [segment], saturatedSources: [])
}

/// Whole-second timestamps keep JSON round-trip equality independent of float formatting.
func wholeSecondNow() -> Date {
    Date(timeIntervalSinceReferenceDate: Date().timeIntervalSinceReferenceDate.rounded())
}

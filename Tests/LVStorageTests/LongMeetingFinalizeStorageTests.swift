import Foundation
import LVCore
import LVTestSupport
import Testing
@testable import LVStorage

/// Storage under the exact access pattern of a post-call finalize of a ~29-minute two-track
/// meeting with a live draft: whole-track reads, then bounded ≤ 30 s reads to the very end,
/// while the recording lock may still be held and the rolling draft is being rewritten.
/// Synthetic audio only.
@Suite("File meeting store: long two-track finalize access pattern", .serialized)
struct LongMeetingFinalizeStorageTests {
    static let origin = HostTime(nanos: 5_000_000_000)
    static let seconds = 28 * 60 + 42.0
    static let unit = 30 * 16_000

    /// Appends `seconds` of synthetic audio in 20 ms chunks with an 850 ms capture gap at 600 s
    /// (zero-filled by the writer when the next chunk arrives) and returns the writer.
    static func record(_ store: FileMeetingStore, _ id: MeetingID, _ source: CaptureSourceID, level: Float) async throws -> any TrackWriting {
        let writer = try await store.trackWriter(id, source: source, origin: origin)
        let chunk = 320
        var signal = SyntheticSpeech.monologue(SyntheticSpeech.Talker(f0: source == .microphone ? 120 : 200, amplitude: level, seed: 5), seconds: seconds)
        let total = signal.count
        var written = 0
        let gapAt = 600 * 16_000, gapLength = 13_600
        while written < total {
            let n = min(chunk, total - written)
            let placed = written >= gapAt ? written + gapLength : written
            try await writer.append(PCMChunk(samples: Array(signal[written..<(written + n)]), start: origin.adding(seconds: Double(placed) / 16_000)))
            written += n
        }
        signal.removeAll()
        return writer
    }

    static func checkFinalizeReads(_ store: FileMeetingStore, _ id: MeetingID, _ source: CaptureSourceID, expectedFrames: Int) async throws {
        let whole = try await store.readTrack(id, source: source)
        #expect(whole.count == expectedFrames)
        #expect(try await store.trackFrameCount(id, source: source) == Int64(expectedFrames))
        var start = 0
        var stitched = 0
        while start < whole.count {
            let end = min(whole.count, start + unit)
            let part = try await store.readTrack(id, source: source, frames: start..<end)
            #expect(part.count == end - start)
            #expect(part.first == whole[start] && part.last == whole[end - 1])
            stitched += part.count
            start = end
        }
        #expect(stitched == whole.count)
        // Ranges reaching past the end are clamped, never an error.
        #expect(try await store.readTrack(id, source: source, frames: (whole.count - 1)..<(whole.count + 5_000)).count == 1)
        #expect(try await store.readTrack(id, source: source, frames: whole.count..<(whole.count + 10)).isEmpty)
    }

    @Test func closedAndOpenEndedTracksServeEveryFinalizeRead() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let header = MeetingHeader(title: "Long", origin: Self.origin, sources: [.microphone, .systemAudio])
        try await store.create(header)
        let expected = Int(Self.seconds * 16_000) + 13_600

        // Microphone closed normally; system track left open-ended (as after a crash or a
        // close that failed) with a trailing partial sample.
        let mic = try await Self.record(store, header.id, .microphone, level: 0.3)
        _ = try await mic.close()
        let system = try await Self.record(store, header.id, .systemAudio, level: 0.2)
        let systemURL = root.paths.trackFile(header.id, source: .systemAudio)
        _ = system // never closed
        let handle = try FileHandle(forWritingTo: systemURL)
        _ = try handle.seekToEnd()
        try handle.synchronize()
        try handle.write(contentsOf: Data([0x7F]))
        try handle.close()

        try await Self.checkFinalizeReads(store, header.id, .microphone, expectedFrames: expected)
        try await Self.checkFinalizeReads(store, header.id, .systemAudio, expectedFrames: expected)
    }

    @Test func publishSucceedsWhileTheRecordingLockIsHeldAndTheDraftIsRewritten() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let header = MeetingHeader(title: "Long", origin: Self.origin, sources: [.microphone])
        try await store.create(header)
        let writer = try await store.trackWriter(header.id, source: .microphone, origin: Self.origin)
        try await writer.append(PCMChunk(samples: Signals.sine(frequency: 200, seconds: 60), start: Self.origin))
        _ = try await writer.close()
        try await store.saveRolling(sampleRolling(revision: 1), for: header.id)
        let lock = try #require(try await store.acquireActiveLock(header.id))
        let trackBefore = try Data(contentsOf: root.paths.trackFile(header.id, source: .microphone))

        // A late rolling save (the live transcriber's loop is cancelled, not awaited, on Stop)
        // racing the finalize publish.
        async let lateDraft: Void = store.saveRolling(sampleRolling(revision: 2), for: header.id)
        let transcript = DerivedTranscript(asrModel: ModelDescriptor(kind: .asr, assetSetId: "t", componentId: "asr", revision: "r"),
                                           diarizerModel: nil,
                                           segments: [rollingSegment("microphone-0", 0, 2, "Hello there.")], saturatedSources: [])
        try await store.publishDerived(transcript, for: header.id)
        try await lateDraft

        let document = try await store.loadDocument(header.id)
        #expect(document.derived?.runID == transcript.runID)
        #expect(document.rolling?.revision == 2)
        #expect(document.isRecordingActive)
        #expect(try Data(contentsOf: root.paths.trackFile(header.id, source: .microphone)) == trackBefore)
        await lock.release()
        #expect(try await store.loadDocument(header.id).isRecordingActive == false)
    }
}

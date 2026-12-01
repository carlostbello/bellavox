import Foundation
import LVCore
import LVTestSupport
import Testing
@testable import LVMeetings

@Suite struct SegmentDeletionTests {
    @Test func deletedSegmentsAreHiddenFromRowsAndExportsAndRestorable() throws {
        var model = DocumentFixtures.model()
        model.apply(.deleteSegment(segmentID: "systemAudio-2000"))
        model.apply(.deleteSegment(segmentID: "does-not-exist"))
        #expect(model.rows.map(\.id) == ["microphone-0", "microphone-4000", "systemAudio-6000", "microphone-7000"])
        #expect(model.deletedSegmentCount == 1)
        #expect(model.edits.deletedSegments == ["systemAudio-2000"])
        #expect(!TranscriptExporter.markdown(model).contains("can you hear me"))
        #expect(!TranscriptExporter.srt(model).contains("can you hear me"))
        #expect(!TranscriptExporter.plainText(model).contains("can you hear me"))
        // Numbering is stable: deleting a segment never renames other speakers.
        #expect(model.rows[1].speakerLabel == "Speaker 3")

        model.apply(.restoreSegment(segmentID: "systemAudio-2000"))
        #expect(model.rows.count == 5)
        model.apply(.deleteSegment(segmentID: "microphone-0"))
        model.apply(.deleteSegment(segmentID: "microphone-4000"))
        model.apply(.restoreAllSegments)
        #expect(model.rows.count == 5 && model.edits.deletedSegments.isEmpty)
    }

    @Test func editorPersistsDeletes() async throws {
        let store = MemoryMeetingStore()
        let header = MeetingFixtures.header(sources: [.microphone, .systemAudio])
        let derived = DerivedTranscript(asrModel: MeetingFixtures.asrModel, diarizerModel: MeetingFixtures.diarizerModel, segments: DocumentFixtures.segments, saturatedSources: [])
        await store.seed(header: header, tracks: [:], derived: derived)
        let editor = MeetingEditor(store: store, meeting: header.id)
        _ = try await editor.perform(.deleteSegment(segmentID: "microphone-0"))
        #expect(await store.edits[header.id]?.deletedSegments == ["microphone-0"])
    }
}

@Suite struct AgentPromptTests {
    @Test func promptCarriesInstructionsMetadataAndEditedTranscript() {
        var model = DocumentFixtures.model()
        model.apply(.renameSpeaker(DocumentFixtures.mic0, name: "Ana"))
        model.apply(.deleteSegment(segmentID: "microphone-7000"))
        let prompt = TranscriptExporter.agentPrompt(model)
        #expect(prompt.contains("action items"))
        #expect(prompt.contains("Meeting: \(model.header.title)"))
        #expect(prompt.contains("Speakers: Ana (Mic)"))
        #expect(prompt.contains("<transcript>\n[00:00:00] Ana (Mic): Good morning."))
        #expect(!prompt.contains("Hmm."))
        #expect(prompt.hasSuffix("</transcript>\n"))
    }
}

/// Capture whose events are pushed by the test while the session records.
actor PushMeetingCapture: MeetingCapturing {
    private var continuation: AsyncStream<SourcedCaptureEvent>.Continuation?

    func start(sources: Set<CaptureSourceID>) async throws -> AsyncStream<SourcedCaptureEvent> {
        let (stream, continuation) = AsyncStream<SourcedCaptureEvent>.makeStream()
        self.continuation = continuation
        return stream
    }

    func send(_ event: SourcedCaptureEvent) {
        continuation?.yield(event)
    }

    func stop() async {
        continuation?.finish()
        continuation = nil
    }
}

@Suite struct MeetingMicMuteTests {
    @Test func mutedMicIsWrittenAsSilenceAndSystemIsUntouched() async throws {
        let origin = MeetingFixtures.origin
        let store = MemoryMeetingStore()
        let capture = PushMeetingCapture()
        let session = MeetingSession(store: store, capture: capture, clock: ManualClock(start: origin))
        #expect(await session.setMicrophoneMuted(true) == false) // nothing recording yet

        _ = try await session.start(title: "Mute")
        let tone = Signals.sine(frequency: 220, seconds: 0.25)
        await capture.send(SourcedCaptureEvent(source: .microphone, event: .audio(PCMChunk(samples: tone, start: origin))))
        // Let the consumer drain before flipping mute so the first chunk is unmuted.
        for _ in 0..<200 {
            if let writer = await store.writers[.microphone], await !writer.chunks.isEmpty { break }
            await Task.yield()
        }
        #expect(await session.setMicrophoneMuted(true))
        await capture.send(SourcedCaptureEvent(source: .microphone, event: .audio(PCMChunk(samples: tone, start: origin.adding(seconds: 0.25)))))
        await capture.send(SourcedCaptureEvent(source: .systemAudio, event: .audio(PCMChunk(samples: tone, start: origin))))
        _ = try await session.stop()

        let mic = try #require(await store.writers[.microphone])
        let micChunks = await mic.chunks
        #expect(micChunks.count == 2)
        #expect(micChunks.first?.samples == tone)
        #expect(micChunks.last?.samples.count == tone.count)
        #expect(micChunks.last?.samples.allSatisfy { $0 == 0 } == true)
        let system = try #require(await store.writers[.systemAudio])
        #expect(await system.chunks.first?.samples == tone)
        #expect(await session.microphoneMuted == false) // reset by stop
    }
}

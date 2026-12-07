import Foundation
import LVCore
import Testing
@testable import LVMeetings

enum DocumentFixtures {
    static let mic0 = SpeakerKey(source: .microphone, slot: 0)
    static let mic1 = SpeakerKey(source: .microphone, slot: 1)
    static let sys0 = SpeakerKey(source: .systemAudio, slot: 0)
    static let sys1 = SpeakerKey(source: .systemAudio, slot: 1)

    static func segment(_ id: String, _ source: CaptureSourceID, _ attribution: Attribution, _ start: Double, _ end: Double, _ text: String) -> TranscriptSegment {
        TranscriptSegment(id: id, source: source, attribution: attribution, start: start, end: end, text: text, words: [])
    }

    static let segments: [TranscriptSegment] = [
        segment("microphone-0", .microphone, .speaker(mic0), 0, 1.5, "Good morning."),
        segment("systemAudio-2000", .systemAudio, .speaker(sys0), 2, 3.25, "Morning, can you hear me?"),
        segment("microphone-4000", .microphone, .speaker(mic1), 4, 5, "Yes we can."),
        segment("systemAudio-6000", .systemAudio, .speaker(sys1), 6, 6.5, "Great"),
        segment("microphone-7000", .microphone, .unknown(.microphone), 7, 7.5, "Hmm."),
    ]

    static func model(edits: MeetingEdits = MeetingEdits()) -> MeetingDocumentModel {
        let derived = DerivedTranscript(
            asrModel: MeetingFixtures.asrModel, diarizerModel: MeetingFixtures.diarizerModel,
            segments: segments, saturatedSources: [.systemAudio]
        )
        return MeetingDocumentModel(header: MeetingFixtures.header(sources: [.microphone, .systemAudio]), derived: derived, edits: edits)
    }
}

@Suite struct MeetingDocumentModelTests {
    @Test func defaultLabelsNumberedByFirstAppearanceWithBadges() {
        let rows = DocumentFixtures.model().rows
        #expect(rows.map(\.speakerLabel) == ["You", "Speaker 1", "You", "Speaker 2", "You"])
        #expect(rows.map(\.sourceBadge) == ["Mic", "System", "Mic", "System", "Mic"])
        #expect(!rows[0].isOverlap && rows[4].speaker == nil)
        #expect(DocumentFixtures.model().speakers.map(\.key) == [DocumentFixtures.sys0, DocumentFixtures.sys1])
    }

    @Test func renameMergeReassignAndEditOverlay() {
        var model = DocumentFixtures.model()
        model.apply(.renameSpeaker(DocumentFixtures.sys0, name: "  Alice "))
        model.apply(.mergeSpeaker(DocumentFixtures.sys1, into: DocumentFixtures.sys0))
        model.apply(.reassignSegment(segmentID: "systemAudio-2000", to: DocumentFixtures.sys1))
        model.apply(.reassignSegment(segmentID: "microphone-0", to: DocumentFixtures.sys1))
        model.apply(.editText(segmentID: "microphone-0", text: "Good morning, everyone."))

        let rows = model.rows
        #expect(rows[0].speakerLabel == "You")
        #expect(rows[0].text == "Good morning, everyone.")
        #expect(rows[0].isTextEdited)
        #expect(rows[0].modelText == "Good morning.")
        #expect(rows[1].speakerLabel == "Alice")
        #expect(rows[1].isReassigned)
        #expect(rows[3].speakerLabel == "Alice")
        #expect(rows[3].speaker == DocumentFixtures.sys0)
        #expect(model.edits.speakerNames[DocumentFixtures.sys0] == "Alice")
        #expect(model.edits.speakerMerges[DocumentFixtures.sys1] == DocumentFixtures.sys0)

        let speakers = model.speakers
        #expect(speakers.map(\.key) == [DocumentFixtures.sys0])
        #expect(speakers.first?.mergedFrom == [DocumentFixtures.sys1])
        #expect(speakers.first?.segmentCount == 2)
    }

    @Test func revertingEditsRemovesOverrides() {
        var model = DocumentFixtures.model()
        model.apply(.editText(segmentID: "microphone-0", text: "Changed"))
        model.apply(.editText(segmentID: "microphone-0", text: "Good morning."))
        #expect(model.edits.textOverrides.isEmpty)

        model.apply(.reassignSegment(segmentID: "systemAudio-2000", to: DocumentFixtures.sys1))
        model.apply(.reassignSegment(segmentID: "systemAudio-2000", to: DocumentFixtures.sys0))
        #expect(model.edits.segmentSpeaker.isEmpty)

        model.apply(.renameSpeaker(DocumentFixtures.sys0, name: "Bob"))
        model.apply(.renameSpeaker(DocumentFixtures.sys0, name: "   "))
        #expect(model.edits.speakerNames.isEmpty)

        model.apply(.mergeSpeaker(DocumentFixtures.sys1, into: DocumentFixtures.sys0))
        model.apply(.unmergeSpeaker(DocumentFixtures.sys1))
        #expect(model.rows[3].speakerLabel == "Speaker 2")
    }

    @Test func mergeCyclesAreHarmless() {
        var model = DocumentFixtures.model()
        model.apply(.mergeSpeaker(DocumentFixtures.sys1, into: DocumentFixtures.sys0))
        model.apply(.mergeSpeaker(DocumentFixtures.sys0, into: DocumentFixtures.sys1))
        #expect(model.edits.speakerMerges.count == 1)
        #expect(model.canonical(DocumentFixtures.sys1) == DocumentFixtures.sys0)
    }

    @Test func unknownSegmentEditsAreIgnoredAndOrphansCounted() {
        var model = DocumentFixtures.model(edits: MeetingEdits(textOverrides: ["gone-1": "old"]))
        model.apply(.editText(segmentID: "missing", text: "x"))
        #expect(model.edits.textOverrides == ["gone-1": "old"])
        #expect(model.orphanedEditCount == 1)
    }

    @Test func editorPersistsEachOperation() async throws {
        let store = MemoryMeetingStore()
        let header = MeetingFixtures.header(sources: [.microphone, .systemAudio])
        let derived = DerivedTranscript(asrModel: MeetingFixtures.asrModel, diarizerModel: nil, segments: DocumentFixtures.segments, saturatedSources: [])
        await store.seed(header: header, tracks: [:], derived: derived)
        let editor = MeetingEditor(store: store, meeting: header.id)

        _ = try await editor.load()
        try await editor.perform(.renameSpeaker(DocumentFixtures.sys0, name: "Bob"))
        let updated = try await editor.perform(.editText(segmentID: "systemAudio-2000", text: "Morning! Can you hear me?"))
        #expect(updated.rows[1].speakerLabel == "Bob")

        let saved = await store.edits[header.id]
        #expect(saved?.speakerNames[DocumentFixtures.sys0] == "Bob")
        #expect(saved?.textOverrides["systemAudio-2000"] == "Morning! Can you hear me?")
        #expect(await store.publishCount == 0)

        let reloaded = MeetingDocumentModel(document: try await store.loadDocument(header.id))
        #expect(reloaded.rows[1].text == "Morning! Can you hear me?")
    }

    /// Two rapid edits whose saves overlap must both survive, in memory and on disk.
    @Test func concurrentEditsNeverOverwriteEachOther() async throws {
        let store = SlowEditsStore()
        let header = MeetingFixtures.header(sources: [.microphone, .systemAudio])
        let derived = DerivedTranscript(asrModel: MeetingFixtures.asrModel, diarizerModel: nil, segments: DocumentFixtures.segments, saturatedSources: [])
        await store.inner.seed(header: header, tracks: [:], derived: derived)
        let editor = MeetingEditor(store: store, meeting: header.id)
        _ = try await editor.load()

        async let first = editor.perform(.editText(segmentID: "microphone-0", text: "Good morning, all."))
        async let second = editor.perform(.deleteSegment(segmentID: "microphone-7000"))
        _ = try await (first, second)

        let saved = await store.inner.edits[header.id]
        #expect(saved?.textOverrides["microphone-0"] == "Good morning, all.")
        #expect(saved?.deletedSegments.contains("microphone-7000") == true)

        // A reload after the saves keeps both edits.
        let reloaded = try await editor.load()
        #expect(reloaded.rows.first?.text == "Good morning, all.")
        #expect(!reloaded.rows.contains { $0.id == "microphone-7000" })
    }
}

@Suite struct TranscriptExporterTests {
    func editedModel() -> MeetingDocumentModel {
        var model = DocumentFixtures.model()
        model.apply(.editText(segmentID: "microphone-0", text: "Good morning, all."))
        return model
    }

    @Test func markdownAppliesEdits() {
        let md = TranscriptExporter.markdown(editedModel())
        #expect(md.hasPrefix("# Weekly sync\n"))
        #expect(md.contains("**You** · Mic · 00:00:00\n\nGood morning, all."))
        #expect(md.contains("**Speaker 1** · System · 00:00:02"))
        #expect(md.contains("used every speaker slot"))
    }

    @Test func srtFormat() {
        let srt = TranscriptExporter.srt(editedModel())
        #expect(srt.hasPrefix("1\n00:00:00,000 --> 00:00:01,500\nYou: Good morning, all.\n\n2\n00:00:02,000 --> 00:00:03,250\nSpeaker 1: Morning, can you hear me?\n\n"))
    }

    @Test func jsonRoundTrips() throws {
        let data = try TranscriptExporter.export(editedModel(), as: .json)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let doc = try decoder.decode(TranscriptExporter.ExportDocument.self, from: data)
        #expect(doc.schemaVersion == 1)
        #expect(doc.title == "Weekly sync")
        #expect(doc.segments.count == 5)
        #expect(doc.segments[0].text == "Good morning, all.")
        #expect(doc.segments[0].speakerLabel == "You")
        #expect(doc.segments[0].edited)
        #expect(doc.segments[0].speaker == nil)
        #expect(doc.saturatedSources == ["systemAudio"])
        #expect(doc.asrModel == "parakeet@r1")
    }

    @Test func timestampFormatting() {
        #expect(TranscriptExporter.srtTimestamp(3_723.0456) == "01:02:03,046")
        #expect(TranscriptExporter.clock(59.9) == "00:00:59")
        #expect(TranscriptExporter.srtTimestamp(.nan) == "00:00:00,000")
        #expect(TranscriptExportFormat.allCases.map(\.fileExtension) == ["md", "srt", "vtt", "json"])
    }
}

/// Delegates to `MemoryMeetingStore`, but each edits save yields for a while so overlapping
/// `MeetingEditor.perform` calls interleave at their suspension points.
actor SlowEditsStore: MeetingStoring {
    let inner = MemoryMeetingStore()
    private var saves = 0

    func create(_ header: MeetingHeader) async throws { try await inner.create(header) }
    func updateHeader(_ header: MeetingHeader) async throws { try await inner.updateHeader(header) }
    func trackWriter(_ id: MeetingID, source: CaptureSourceID, origin: HostTime) async throws -> any TrackWriting {
        try await inner.trackWriter(id, source: source, origin: origin)
    }
    func readTrack(_ id: MeetingID, source: CaptureSourceID) async throws -> [Float] { try await inner.readTrack(id, source: source) }
    func publishDerived(_ transcript: DerivedTranscript, for id: MeetingID) async throws { try await inner.publishDerived(transcript, for: id) }
    func loadDocument(_ id: MeetingID) async throws -> MeetingDocument { try await inner.loadDocument(id) }
    func saveEdits(_ edits: MeetingEdits, for id: MeetingID) async throws {
        saves += 1
        // The first save is the slowest, so an unserialized second save would land first.
        let delay = saves == 1 ? 50 : 5
        try await Task.sleep(for: .milliseconds(delay))
        try await inner.saveEdits(edits, for: id)
    }
    func list() async throws -> [MeetingHeader] { try await inner.list() }
    func delete(_ id: MeetingID) async throws { try await inner.delete(id) }
    func purge(olderThan: Date) async throws { try await inner.purge(olderThan: olderThan) }
}

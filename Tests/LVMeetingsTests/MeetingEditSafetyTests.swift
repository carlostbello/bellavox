import Foundation
import LVCore
import Testing
@testable import LVMeetings

@Suite struct MeetingEditSafetyTests {
    @Test func visibleTranscriptLinesExcludeDeletedAndUseCorrections() {
        var model = DocumentFixtures.model()
        model.apply(.deleteSegment(segmentID: "systemAudio-2000"))
        model.apply(.editText(segmentID: "microphone-0", text: "Good morning, all."))
        let lines = model.visibleTranscriptLines
        #expect(lines.map(\.text) == ["Good morning, all.", "Yes we can.", "Great", "Hmm."])
        #expect(!lines.contains { $0.text.contains("hear me") })
        #expect(lines.map(\.start) == lines.map(\.start).sorted())
    }

    @Test func blankCorrectionsAreDroppedFromLines() {
        var model = DocumentFixtures.model()
        model.apply(.editText(segmentID: "microphone-7000", text: "   "))
        #expect(!model.visibleTranscriptLines.contains { $0.start == 7 })
    }

    @Test func unsavedDraftsSurviveOnlyWhenTheyDiffer() {
        var model = DocumentFixtures.model()
        model.apply(.editText(segmentID: "microphone-0", text: "Saved text"))
        let drafts = [
            "microphone-0": "Saved text",              // equals stored text: dropped
            "microphone-4000": "Yes, we can!",         // still unsaved: kept
            "gone-segment": "orphan",                  // row no longer exists: dropped
        ]
        #expect(model.unsavedTextDrafts(drafts) == ["microphone-4000": "Yes, we can!"])

        model.apply(.renameSpeaker(DocumentFixtures.sys0, name: "Bob"))
        let names = [DocumentFixtures.sys0: "Bob", DocumentFixtures.mic0: "Alice"]
        #expect(model.unsavedNameDrafts(names) == [DocumentFixtures.mic0: "Alice"])
    }

    @Test func onlyTextChangingOperationsInvalidateNotes() {
        #expect(MeetingEditOperation.editText(segmentID: "a", text: "b").affectsTranscriptText)
        #expect(MeetingEditOperation.deleteSegment(segmentID: "a").affectsTranscriptText)
        #expect(MeetingEditOperation.restoreAllSegments.affectsTranscriptText)
        #expect(!MeetingEditOperation.renameSpeaker(DocumentFixtures.mic0, name: "A").affectsTranscriptText)
        #expect(!MeetingEditOperation.mergeSpeaker(DocumentFixtures.mic0, into: DocumentFixtures.mic1).affectsTranscriptText)
    }

    @Test func sourceLossesReportPartialAndDroppedSources() {
        let both = MeetingFixtures.header(sources: [.microphone, .systemAudio])
        let partial = MeetingRecordingSummary(header: both, tracks: [], issues: [.captureFailed(.systemAudio, .tapCreationFailed(status: 1))])
        #expect(partial.sourceLosses == [.partial(.systemAudio)])
        #expect(!partial.systemAudioUnavailable)

        let micOnly = MeetingFixtures.header(sources: [.microphone])
        let dropped = MeetingRecordingSummary(header: micOnly, tracks: [], issues: [
            .captureFailed(.systemAudio, .systemAudioPermissionDenied),
            .writeFailed(.systemAudio),
        ])
        #expect(dropped.sourceLosses == [.notRecorded(.systemAudio)])
        #expect(dropped.systemAudioUnavailable)

        let micLost = MeetingRecordingSummary(header: both, tracks: [], issues: [.writeFailed(.microphone)])
        #expect(micLost.sourceLosses == [.partial(.microphone)])

        let clean = MeetingRecordingSummary(header: both, tracks: [], issues: [])
        #expect(clean.sourceLosses.isEmpty)
    }
}

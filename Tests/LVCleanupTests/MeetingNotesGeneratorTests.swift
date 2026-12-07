import Foundation
import LVCore
import Synchronization
import Testing
@testable import LVCleanup

/// Records every prompt/instructions pair; replies from a script.
final class RecordingLanguageModel: LanguageModelClient {
    private let state: Mutex<(replies: [String], prompts: [String], instructions: [String], tokens: [Int])>
    let availabilityValue: CleanupAvailability

    init(availability: CleanupAvailability = .available, replies: [String]) {
        self.availabilityValue = availability
        self.state = Mutex((replies, [], [], []))
    }

    var prompts: [String] { state.withLock { $0.prompts } }
    var instructions: [String] { state.withLock { $0.instructions } }
    var tokenCaps: [Int] { state.withLock { $0.tokens } }

    func availability() async -> CleanupAvailability { availabilityValue }

    func respond(prompt: String, instructions: String, maximumResponseTokens: Int) async throws -> String {
        try state.withLock { s in
            s.prompts.append(prompt)
            s.instructions.append(instructions)
            s.tokens.append(maximumResponseTokens)
            guard !s.replies.isEmpty else { throw FakeError.guardrail }
            return s.replies.removeFirst()
        }
    }
}

private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

private let transcript: [MeetingTranscriptLine] = [
    MeetingTranscriptLine(start: 0, end: 5, text: "Okay, let's get started with the release planning for version four.", speakerLabel: "You"),
    MeetingTranscriptLine(start: 5, end: 12, text: "The main blocker is the migration script, which still fails on large accounts.", speakerLabel: "Them"),
    MeetingTranscriptLine(start: 12, end: 20, text: "We agreed to ship on Friday if the migration passes the staging run on Thursday."),
]

private let calendar = MeetingCalendarContext(eventIdentifier: "e1", title: "  Weekly   sync ", start: fixedDate, end: fixedDate.addingTimeInterval(1800), provider: .zoom)

@Suite struct MeetingNotesGeneratorTests {
    func generator(_ model: any LanguageModelClient, enabled: Bool = true, configuration: MeetingNotesGenerator.Configuration = MeetingNotesGenerator.Configuration()) -> MeetingNotesGenerator {
        MeetingNotesGenerator(isEnabled: { enabled }, client: model, configuration: configuration, now: { fixedDate })
    }

    @Test func provisionalTitleIsGenerated() async {
        let model = RecordingLanguageModel(replies: ["\"Version Four Release Planning.\""])
        let outcome = await generator(model).provisionalNotes(from: transcript)
        #expect(outcome == .generated(MeetingNotes(title: "Version Four Release Planning", summary: "", generatedAt: fixedDate, isProvisional: true)))
        #expect(model.instructions == [MeetingNotesGenerator.provisionalInstructions])
        #expect(model.prompts.first?.contains("[00:00] You: Okay") == true)
        #expect(model.prompts.first?.contains("[00:05] Them: The main blocker") == true)
        #expect(model.tokenCaps == [32])
    }

    @Test func provisionalAcceptsTitleLabel() async {
        let model = RecordingLanguageModel(replies: ["Title: Release Planning"])
        #expect(await generator(model).provisionalNotes(from: transcript).notes?.title == "Release Planning")
    }

    @Test func finalTitleAndSummaryAreGeneratedAndSummaryCappedAtTwoSentences() async {
        let reply = """
        TITLE: Version 4 Release Plan
        SUMMARY: The team reviewed the migration blocker for large accounts. They agreed to ship on Friday if \
        Thursday's staging run passes. Everyone was happy.
        """
        let model = RecordingLanguageModel(replies: [reply])
        let outcome = await generator(model).finalNotes(from: transcript, calendar: calendar)
        guard case .generated(let notes) = outcome else {
            Issue.record("expected generated, got \(outcome)")
            return
        }
        #expect(notes.title == "Version 4 Release Plan")
        #expect(notes.summary == "The team reviewed the migration blocker for large accounts. They agreed to ship on Friday if Thursday's staging run passes.")
        #expect(!notes.isProvisional)
        #expect(notes.generatedAt == fixedDate)
        #expect(model.prompts.first?.hasPrefix("Calendar event title (may be generic): Weekly sync") == true)
        #expect(model.instructions == [MeetingNotesGenerator.finalInstructions])
    }

    @Test func disabledFallsBackToCalendarTitleWithoutCallingModel() async {
        let model = RecordingLanguageModel(replies: ["Anything"])
        let g = generator(model, enabled: false)
        #expect(await g.availability() == .disabledByUser)
        let outcome = await g.finalNotes(from: transcript, calendar: calendar)
        #expect(outcome == .fallback(MeetingNotes(title: "Weekly sync", summary: "", generatedAt: fixedDate, isProvisional: false), .disabled))
        #expect(await g.provisionalNotes(from: transcript) == .fallback(nil, .disabled))
        #expect(model.prompts.isEmpty)
    }

    @Test func unavailableModelFallsBack() async {
        let model = RecordingLanguageModel(availability: .unavailable(reason: "appleIntelligenceNotEnabled"), replies: ["X"])
        let g = generator(model)
        #expect(await g.availability() == .unavailable(reason: "appleIntelligenceNotEnabled"))
        #expect(await g.provisionalNotes(from: transcript, calendar: calendar) == .fallback(MeetingNotes(title: "Weekly sync", summary: "", generatedAt: fixedDate, isProvisional: true), .unavailable))
        #expect(model.prompts.isEmpty)
    }

    @Test func tooLittleTranscriptSkipsModel() async {
        let model = RecordingLanguageModel(replies: ["X"])
        let outcome = await generator(model).provisionalNotes(from: [MeetingTranscriptLine(start: 0, end: 1, text: "Hello?")])
        #expect(outcome == .fallback(nil, .tooShort))
        #expect(model.prompts.isEmpty)
    }

    @Test func invalidOutputsFallBack() async {
        let bad = [
            "Sure! Here is a title: Release Planning",
            "Release Planning\nThis meeting was about releases.",
            "",
            "A title that is far far far far far far too long to be a reasonable meeting title at all",
            "12345",
        ]
        for reply in bad {
            let model = RecordingLanguageModel(replies: [reply])
            #expect(await generator(model).provisionalNotes(from: transcript) == .fallback(nil, .validationFailed), "reply: \(reply)")
        }
        let badFinal = [
            "Here are the notes:\nTITLE: X Y\nSUMMARY: Something happened.",
            "SUMMARY: Something.\nTITLE: Plan",
            "TITLE: Plan",
            "TITLE: Plan\nSUMMARY: I'm sorry, I can't summarise this.",
            "TITLE: Plan\nSUMMARY: " + String(repeating: "word ", count: 120) + ".",
        ]
        for reply in badFinal {
            let model = RecordingLanguageModel(replies: [reply])
            #expect(await generator(model).finalNotes(from: transcript) == .fallback(nil, .validationFailed), "reply: \(reply)")
        }
    }

    @Test func generationErrorFallsBack() async {
        let model = RecordingLanguageModel(replies: [])
        #expect(await generator(model).finalNotes(from: transcript) == .fallback(nil, .generationError))
    }

    @Test func timeoutHoldsEvenIfModelIgnoresCancellation() async {
        let config = MeetingNotesGenerator.Configuration(provisionalTimeout: .milliseconds(150))
        let g = MeetingNotesGenerator(isEnabled: { true }, client: FakeLanguageModel(behavior: .ignoreCancellation(seconds: 2, "Late Title")), configuration: config, now: { fixedDate })
        let started = ContinuousClock.now
        #expect(await g.provisionalNotes(from: transcript) == .fallback(nil, .timeout))
        #expect(ContinuousClock.now - started < .seconds(1.5))
    }

    @Test func excerptIsBounded() async {
        let long = (0..<500).map { MeetingTranscriptLine(start: Double($0) * 10, end: Double($0) * 10 + 9, text: "Line \($0) talks about topic \($0 % 7) at some length to fill the budget.") }
        let config = MeetingNotesGenerator.Configuration(provisionalExcerptCharacters: 1_000)
        let model = RecordingLanguageModel(replies: ["Topic Review"])
        _ = await generator(model, configuration: config).provisionalNotes(from: long)
        let prompt = model.prompts.first ?? ""
        #expect(prompt.count <= 1_000 + "Transcript so far:\n".count)
        #expect(prompt.contains("Line 0 "))
        #expect(prompt.contains("Line 499 "))
        #expect(prompt.contains("\n[…]\n"))
        #expect((240..<270).contains { prompt.contains("Line \($0) ") })
        #expect(!prompt.contains("Line 100 "))
    }

    @Test func sentenceSplitting() {
        #expect(NotesValidator.sentences("One. Two! Three? Four") == ["One.", "Two!", "Three?", "Four"])
        #expect(NotesValidator.sentences("Version 4.2 shipped. Done...") == ["Version 4.2 shipped.", "Done..."])
        #expect(NotesValidator.cleanSummary("A. B. C.", maximumCharacters: 100) == "A. B.")
    }
}

@Suite struct FoundationModelsChapterJudgeTests {
    let window = MeetingTopicWindow(currentChapterTitle: "Release planning", previousExcerpt: "we ship friday", excerpt: String(repeating: "Now let's talk about hiring for the design team. ", count: 3), windowStart: 180, windowEnd: 360)

    func judge(_ model: any LanguageModelClient, enabled: Bool = true) -> FoundationModelsChapterJudge {
        FoundationModelsChapterJudge(isEnabled: { enabled }, client: model, timeout: .seconds(2))
    }

    @Test func parsesNewAndContinue() async {
        #expect(await judge(RecordingLanguageModel(replies: ["NEW: Design Team Hiring"])).judge(window) == .newChapter(title: "Design Team Hiring"))
        #expect(await judge(RecordingLanguageModel(replies: ["CONTINUE"])).judge(window) == .continued)
        #expect(await judge(RecordingLanguageModel(replies: ["continue."])).judge(window) == .continued)
        #expect(await judge(RecordingLanguageModel(replies: ["**NEW: \"Hiring\"**"])).judge(window) == .newChapter(title: "Hiring"))
    }

    @Test func promptCarriesContextAndBoundedExcerpt() async {
        let model = RecordingLanguageModel(replies: ["CONTINUE"])
        _ = await judge(model).judge(window)
        let prompt = model.prompts.first ?? ""
        #expect(prompt.contains("Current chapter: Release planning"))
        #expect(prompt.contains("we ship friday"))
        #expect(prompt.contains("hiring for the design team"))
        #expect(model.instructions == [FoundationModelsChapterJudge.instructions])
    }

    @Test func rejectsInvalidOutput() async {
        for reply in ["Sure, CONTINUE", "NEW:", "NEW: Hiring\nBecause the topic changed", "Maybe", "NEW: Sure here is a title"] {
            #expect(await judge(RecordingLanguageModel(replies: [reply])).judge(window) == nil, "reply: \(reply)")
        }
    }

    @Test func continueWithoutCurrentChapterIsInvalid() async {
        var first = window
        first.currentChapterTitle = nil
        #expect(await judge(RecordingLanguageModel(replies: ["CONTINUE"])).judge(first) == nil)
        #expect(await judge(RecordingLanguageModel(replies: ["NEW: Kickoff"])).judge(first) == .newChapter(title: "Kickoff"))
    }

    @Test func unavailableDisabledOrTooShortReturnNil() async {
        let model = RecordingLanguageModel(availability: .unavailable(reason: "modelNotReady"), replies: ["CONTINUE"])
        #expect(await judge(model).judge(window) == nil)
        let disabled = RecordingLanguageModel(replies: ["CONTINUE"])
        #expect(await judge(disabled, enabled: false).judge(window) == nil)
        var short = window
        short.excerpt = "ok"
        let tiny = RecordingLanguageModel(replies: ["CONTINUE"])
        #expect(await judge(tiny).judge(short) == nil)
        #expect(model.prompts.isEmpty && disabled.prompts.isEmpty && tiny.prompts.isEmpty)
    }
}

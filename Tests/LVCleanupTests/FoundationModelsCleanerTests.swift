import Foundation
import LVCore
import Synchronization
import Testing
@testable import LVCleanup

/// Scripted stand-in for Foundation Models. Never touches the real framework.
struct FakeLanguageModel: LanguageModelClient {
    enum Behavior: Sendable {
        case reply(String)
        case fail
        /// Cooperative: honours task cancellation.
        case sleepThenReply(seconds: Double, String)
        /// Non-cooperative: ignores cancellation (proves the deadline still holds).
        case ignoreCancellation(seconds: Double, String)
    }

    var availabilityValue: CleanupAvailability = .available
    var behavior: Behavior
    let calls = CallCounter()

    func availability() async -> CleanupAvailability { availabilityValue }

    func respond(prompt: String, instructions: String, maximumResponseTokens: Int) async throws -> String {
        calls.increment()
        switch behavior {
        case .reply(let text):
            return text
        case .fail:
            throw FakeError.guardrail
        case .sleepThenReply(let seconds, let text):
            try await Task.sleep(for: .seconds(seconds))
            return text
        case .ignoreCancellation(let seconds, let text):
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { c.resume() }
            }
            return text
        }
    }
}

enum FakeError: Error { case guardrail }

final class CallCounter: Sendable {
    private let value = Mutex(0)
    func increment() { value.withLock { $0 += 1 } }
    var count: Int { value.withLock { $0 } }
}

@Suite struct FoundationModelsCleanerTests {
    let input = "um so i think we should ship the release on friday after the review"
    let good = "So I think we should ship the release on Friday after the review."

    func cleaner(_ model: FakeLanguageModel, enabled: Bool = true) -> FoundationModelsCleaner {
        FoundationModelsCleaner(isEnabled: { enabled }, client: model)
    }

    func deadline(_ seconds: Double = 3) -> ContinuousClock.Instant {
        ContinuousClock.now.advanced(by: .seconds(seconds))
    }

    @Test func goodOutputIsCleaned() async {
        let outcome = await cleaner(FakeLanguageModel(behavior: .reply(good))).clean(input, context: RuleContext(), deadline: deadline())
        #expect(outcome == .cleaned(good))
    }

    @Test func disabledByUserNeverCallsModel() async {
        let model = FakeLanguageModel(behavior: .reply(good))
        let c = cleaner(model, enabled: false)
        #expect(await c.availability() == .disabledByUser)
        #expect(await c.clean(input, context: RuleContext(), deadline: deadline()) == .unchanged(.disabled))
        #expect(model.calls.count == 0)
    }

    @Test func unavailableModel() async {
        let model = FakeLanguageModel(availabilityValue: .unavailable(reason: "appleIntelligenceNotEnabled"), behavior: .reply(good))
        let c = cleaner(model)
        #expect(await c.availability() == .unavailable(reason: "appleIntelligenceNotEnabled"))
        #expect(await c.clean(input, context: RuleContext(), deadline: deadline()) == .unchanged(.unavailable))
        #expect(model.calls.count == 0)
    }

    @Test func inputBounds() async {
        let c = cleaner(FakeLanguageModel(behavior: .reply(good)))
        #expect(await c.clean("hi there", context: RuleContext(), deadline: deadline()) == .unchanged(.tooShort))
        let long = String(repeating: "word ", count: 300)
        #expect(await c.clean(long, context: RuleContext(), deadline: deadline()) == .unchanged(.tooLong))
    }

    @Test func generationErrorFallsBack() async {
        let outcome = await cleaner(FakeLanguageModel(behavior: .fail)).clean(input, context: RuleContext(), deadline: deadline())
        #expect(outcome == .unchanged(.generationError))
    }

    @Test func invalidOutputFallsBack() async {
        let chatty = "Sure! Here is the corrected text: So I think we should ship the release on Friday."
        let outcome = await cleaner(FakeLanguageModel(behavior: .reply(chatty))).clean(input, context: RuleContext(), deadline: deadline())
        #expect(outcome == .unchanged(.validationFailed))
    }

    @Test func timeoutWithCooperativeModel() async {
        let started = ContinuousClock.now
        let outcome = await cleaner(FakeLanguageModel(behavior: .sleepThenReply(seconds: 5, good))).clean(input, context: RuleContext(), deadline: deadline(0.15))
        #expect(outcome == .unchanged(.timeout))
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test func timeoutHoldsEvenIfModelIgnoresCancellation() async {
        let started = ContinuousClock.now
        let outcome = await cleaner(FakeLanguageModel(behavior: .ignoreCancellation(seconds: 2, good))).clean(input, context: RuleContext(), deadline: deadline(0.15))
        #expect(outcome == .unchanged(.timeout))
        #expect(ContinuousClock.now - started < .seconds(1.5))
    }

    @Test func expiredDeadlineSkipsModel() async {
        let model = FakeLanguageModel(behavior: .reply(good))
        let outcome = await cleaner(model).clean(input, context: RuleContext(), deadline: ContinuousClock.now.advanced(by: .seconds(-1)))
        #expect(outcome == .unchanged(.timeout))
        #expect(model.calls.count == 0)
    }

    @Test func callerCancellation() async {
        let c = cleaner(FakeLanguageModel(behavior: .sleepThenReply(seconds: 5, good)))
        let input = self.input
        let deadline = self.deadline(10)
        let task = Task { await c.clean(input, context: RuleContext(), deadline: deadline) }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        #expect(await task.value == .unchanged(.cancelled))
    }

    @Test func dictionaryTermsMustSurvive() async {
        let spoken = "we met with OpenAI about the new research agreement"
        let context = RuleContext(dictionary: [DictionaryEntry(heard: "open ai", replacement: "OpenAI")])
        let outcome = await cleaner(FakeLanguageModel(behavior: .reply("We met with Open AI about the new research agreement."))).clean(spoken, context: context, deadline: deadline())
        #expect(outcome == .unchanged(.validationFailed))
    }

    @Test(arguments: [
        ("Please close the window after the meeting.", "Please open the window after the meeting."),
        ("When I mean this, say what I mean here.", "When this, say what here."),
        ("Send the draft to Alice and the slides to John.", "Send the draft to John and the slides to Alice."),
        ("Let's eat, everyone.", "Let's eat everyone."),
        ("Um den Termin geht es morgen.", "Den Termin geht es morgen."),
        ("Are we shipping on Friday?", "Are we shipping on Friday.")
    ])
    func rejectsMeaningChangingStructuralEdits(source: String, candidate: String) async {
        let outcome = await cleaner(FakeLanguageModel(behavior: .reply(candidate)))
            .clean(source, context: RuleContext(), deadline: deadline())
        #expect(outcome == .unchanged(.validationFailed))
    }

    @Test(arguments: [
        "Call 1.23 at the prompt.", "First line\nSecond line", "Contact sam@example.net.",
        "Bitte öffnen Sie das Fenster."
    ])
    func structuredInputStaysOutOfModel(source: String) async {
        let model = FakeLanguageModel(behavior: .reply(good))
        let outcome = await cleaner(model).clean(source, context: RuleContext(), deadline: deadline())
        #expect(outcome == .unchanged(.validationFailed))
        #expect(model.calls.count == 0)
    }
}

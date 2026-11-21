import Foundation
import LVCore
import Testing
@testable import LVText

@Suite struct CleanupValidatorTests {
    let original = "um so i think we should ship the release on friday after the review"

    @Test func acceptsFaithfulCleanup() {
        let candidate = "So I think we should ship the release on Friday after the review."
        #expect(CleanupValidator.failure(candidate: candidate, original: original) == nil)
        #expect(CleanupValidator.validate(candidate: candidate, original: original) == nil)
    }

    @Test func rejectsEmpty() {
        #expect(CleanupValidator.failure(candidate: "   ", original: original) == .empty)
        #expect(CleanupValidator.validate(candidate: "", original: original) == .validationFailed)
    }

    @Test func rejectsLengthBlowUp() {
        let candidate = original + " and also we should plan the next quarter roadmap with every team in detail"
        #expect(CleanupValidator.failure(candidate: candidate, original: original) == .lengthRatio)
    }

    @Test func shortPhrasesHaveAbsoluteFloor() {
        // Ratio is far outside bounds but within 24 characters: length check passes.
        #expect(CleanupValidator.failure(candidate: "Okay, thanks so much.", original: "okay thanks") != .lengthRatio)
    }

    @Test func rejectsPreamblesNotInInput() {
        let candidate = "Sure! So I think we should ship the release on Friday after the review."
        #expect(CleanupValidator.failure(candidate: candidate, original: original) == .preamble)
        let refusal = "I'm sorry, I can't help with the release on Friday after the review."
        #expect(CleanupValidator.failure(candidate: refusal, original: original) == .preamble)
    }

    @Test func allowsPreambleWordWhenSpoken() {
        let spoken = "sure we can ship the release on friday after the review"
        let candidate = "Sure, we can ship the release on Friday after the review."
        #expect(CleanupValidator.failure(candidate: candidate, original: spoken) == nil)
    }

    @Test func rejectsLowContentOverlap() {
        let candidate = "We will launch the product next week following approval meetings."
        #expect(CleanupValidator.failure(candidate: candidate, original: original) == .contentOverlap)
    }

    @Test func rejectsNewDigits() {
        let candidate = "So I think we should ship the release on Friday the 13th after the review."
        #expect(CleanupValidator.failure(candidate: candidate, original: original) == .newDigits)
    }

    @Test func keepsExistingDigits() {
        let spoken = "call me at 5 tomorrow about the 2 contracts please"
        #expect(CleanupValidator.failure(candidate: "Call me at 5 tomorrow about the 2 contracts, please.", original: spoken) == nil)
    }

    @Test func rejectsNewURLsAndEmails() {
        let spoken = "send the notes to the design team after the meeting today"
        #expect(CleanupValidator.failure(candidate: "Send the notes to the design team after the meeting today at example.com", original: spoken) == .newURL)
        #expect(CleanupValidator.failure(candidate: "Send the notes to design@example.com after the meeting today", original: spoken) == .newEmail)
    }

    @Test func rejectsCodeFencesAndOuterQuotes() {
        let spoken = "please review the pull request before lunch today"
        #expect(CleanupValidator.failure(candidate: "```\nPlease review the pull request before lunch today.\n```", original: spoken) == .codeFence)
        #expect(CleanupValidator.failure(candidate: "\"Please review the pull request before lunch today.\"", original: spoken) == .outerQuotes)
    }

    @Test func requiresDictionaryTermsPreserved() {
        let dict = [DictionaryEntry(heard: "open ai", replacement: "OpenAI")]
        let spoken = "we met with OpenAI about the new research agreement"
        #expect(CleanupValidator.failure(candidate: "We met with Open AI about the new research agreement.", original: spoken, dictionary: dict) == .dictionaryTermLost)
        #expect(CleanupValidator.failure(candidate: "We met with OpenAI about the new research agreement.", original: spoken, dictionary: dict) == nil)
    }

    @Test func helperTokenizers() {
        #expect(CleanupValidator.digitRuns("a1b22c333") == ["1", "22", "333"])
        #expect(CleanupValidator.looksLikeDomain("example.com"))
        #expect(!CleanupValidator.looksLikeDomain("e.g"))
        #expect(CleanupValidator.startsWithPhrase("“Sure thing", "sure"))
        #expect(!CleanupValidator.startsWithPhrase("Surely not", "sure"))
    }
}

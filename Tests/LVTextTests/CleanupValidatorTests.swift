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

    @Test func rejectsReplyOpenersAndNewPreamblePunctuation() {
        #expect(CleanupValidator.failure(candidate: "Sure we can help", original: "we can sure help") == .preamble)
        #expect(CleanupValidator.failure(candidate: "Send: the notes today", original: "send the notes today") == .preamble)
        #expect(CleanupValidator.validate(candidate: "Here’s the cleaned transcript: Ship it.", original: "ship it") == .validationFailed)
    }

    @Test func negationsAndNumericSequenceMustMatchExactly() {
        #expect(CleanupValidator.failure(candidate: "I want it", original: "I do not want it") == .negationChanged)
        #expect(CleanupValidator.failure(candidate: "I do not want it", original: "I want it") == .negationChanged)
        #expect(CleanupValidator.failure(candidate: "I will not", original: "I won’t") == .negationChanged)
        #expect(CleanupValidator.failure(candidate: "I never said it", original: "I never never said it") == .negationChanged)
        #expect(CleanupValidator.failure(candidate: "Use 14 first", original: "Use 14 twice, 14 first") == .newDigits)
        #expect(CleanupValidator.failure(candidate: "Use 2 and 1", original: "Use 1 and 2") == .newDigits)
        #expect(CleanupValidator.failure(candidate: "用二", original: "用一") == .newDigits)
    }

    @Test func additionsMustReplaceDroppedWordsAndFitTheBudget() {
        #expect(CleanupValidator.failure(candidate: "We meet quickly later.", original: "We meet later.") == .addedWords)
        #expect(CleanupValidator.failure(candidate: "We had a groom check at 3:30.", original: "We had a room check at 3:30.") == nil)
        #expect(CleanupValidator.failure(candidate: "We should send the technical report tomorrow after Mina reviews it.",
                                         original: "We should draft the design outline tomorrow after Mark reviews it.") == .addedWords)
    }

    @Test func keepsExplicitCorrectionsAndContractions() {
        #expect(CleanupValidator.failure(candidate: "Wednesday.", original: "tuesday, no wait, wednesday") == nil)
        #expect(CleanupValidator.failure(candidate: "I am going.", original: "I’m going.") == nil)
        #expect(CleanupValidator.failure(candidate: "Here is the draft.", original: "hear is the draft.") == nil)
    }

    @Test func allowsPreambleWordWhenSpoken() {
        let spoken = "sure we can ship the release on friday after the review"
        let candidate = "Sure, we can ship the release on Friday after the review."
        #expect(CleanupValidator.failure(candidate: candidate, original: spoken) == nil)
    }

    @Test func rejectsLowContentOverlap() {
        let candidate = "Ship the release."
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
        #expect(CleanupValidator.looksLikeDomain("example.com"))
        #expect(!CleanupValidator.looksLikeDomain("e.g"))
        #expect(CleanupValidator.words("I’ll say ‘no’") == ["i'll", "say", "no"])
    }
}

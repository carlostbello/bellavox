// Reference cases from anomalyco/hex at 7a69efd.
import Testing
@testable import LVText

@Suite struct HexCleanupValidatorTests {
    @Test(arguments: [
        ("we should use cloud code on tuesday, no wait, wednesday", "We should use Claude Code on Wednesday.", true),
    ])
    func misheardWordsAndSpokenSelfCorrectionsAreAccepted(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("meet at ten on thursday and bring the notes", "Meet at ten on Thursday, and bring the notes.", true),
    ])
    func punctuationAndCaseChangesAreAccepted(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("call me at 555 0100", "call me at 555 0101", false),
        ("see you at ten", "see you at 10", false),
    ])
    func digitChangesAreRejected(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("do not delete the file", "delete the file", false),
        ("I don't think that is right", "I think that is right", false),
    ])
    func aLostNegationIsRejected(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("I will go tomorrow", "I will not go tomorrow", false),
    ])
    func anAddedNegationIsRejected(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("ship it", String(repeating: "ship it ", count: 30), false),
    ])
    func runawayLengthIsRejected(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("", "", false),
        ("ship it", "   ", false),
    ])
    func anEmptyAnswerOrTranscriptIsRejected(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("what time is the meeting", "The weather tomorrow will be sunny and warm.", false),
    ])
    func anAnswerWithLittleOverlapIsRejected(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("can you find that article about the quarterly report and send it to me", "I found one article about the quarterly report and sent it to you.", CleanupValidationFailure.addedWords),
    ])
    func anAnsweredRequestIsRejected(example: (original: String, candidate: String, failure: CleanupValidationFailure)) {
        #expect(CleanupValidator.failure(candidate: example.candidate, original: example.original) == example.failure)
    }

    @Test(arguments: [
        ("would you say", "Yes, I would say.", CleanupValidationFailure.addedWords),
        ("sure, would you say", "Yes, would you say.", CleanupValidationFailure.preamble),
    ])
    func aRepliedToSentenceIsRejected(example: (original: String, candidate: String, failure: CleanupValidationFailure)) {
        #expect(CleanupValidator.failure(candidate: example.candidate, original: example.original) == example.failure)
    }

    @Test(arguments: [
        ("the quarterly report needs a short summary for the sales team before the meeting on monday", "Sure, I can help with that. Here's the cleaned transcript: The quarterly report needs a short summary for the sales team before the meeting on Monday.", CleanupValidationFailure.addedWords),
    ])
    func aPreambleBeforeALongTranscriptIsRejected(example: (original: String, candidate: String, failure: CleanupValidationFailure)) {
        #expect(CleanupValidator.failure(candidate: example.candidate, original: example.original) == example.failure)
    }

    @Test(arguments: [
        ("sure here is the plan for the launch and i can help with that", "Sure, I can help with that. Here's the plan for the launch.", CleanupValidationFailure.preamble),
    ])
    func aPreamblePhraseTheTranscriptNeverSaidIsRejected(example: (original: String, candidate: String, failure: CleanupValidationFailure)) {
        #expect(CleanupValidator.failure(candidate: example.candidate, original: example.original) == example.failure)
    }

    @Test(arguments: [
        ("bring these to the meeting", "Bring these: notes.", CleanupValidationFailure.preamble),
    ])
    func anAddedColonInTheFirstClauseIsRejected(example: (original: String, candidate: String, failure: CleanupValidationFailure)) {
        #expect(CleanupValidator.failure(candidate: example.candidate, original: example.original) == example.failure)
    }

    @Test(arguments: [
        ("i will call you tomorrow", "I will definitely call you tomorrow morning.", CleanupValidationFailure.addedWords),
    ])
    func wordsTheSpeakerNeverSaidAreRejected(example: (original: String, candidate: String, failure: CleanupValidationFailure)) {
        #expect(CleanupValidator.failure(candidate: example.candidate, original: example.original) == example.failure)
    }

    @Test(arguments: [
        ("i will call you tomorrow", "I will definitely call you tomorrow.", CleanupValidationFailure.addedWords),
    ])
    func aPureInsertionIsRejected(example: (original: String, candidate: String, failure: CleanupValidationFailure)) {
        #expect(CleanupValidator.failure(candidate: example.candidate, original: example.original) == example.failure)
    }

    @Test(arguments: [
        ("we should use cloud code on tuesday, no wait, wednesday", "We should use Claude Code on Wednesday.", true),
        ("open get hub and cloud code", "Open GitHub and Claude Code.", true),
        ("open the file in vs code", "Open the file in VS Code.", true),
    ])
    func misheardAndReplacedWordsPassTheAddedWordRule(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("i i think we should ship", "I think we should ship.", true),
        ("we we should ship it", "We should ship it.", true),
        ("i'll send it tomorrow, i mean, i'll send it today", "I'll send it today.", true),
        ("i want, i mean, i need the report", "I need the report.", true),
    ])
    func stuttersAndRepeatedPronounSelfCorrectionsAreAccepted(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("i'll send it tomorrow, i mean, i'll send it today", "I'll send it today.", true),
        ("i want, i mean, i need the report", "I need the report.", true),
        ("send it on tuesday actually wednesday", "Send it on Wednesday.", true),
        ("the the the build is broken", "The build is broken.", true),
    ])
    func aSelfCorrectionMarkerExplainsAShortCleanup(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("first send the quarterly report to the sales team and then ask them to review the numbers before friday because the board meeting moved up and we need everything signed off by thursday afternoon at the latest", "First send the quarterly report to the sales team.", CleanupValidationFailure.contentOverlap),
        ("remind me to buy milk and eggs and bread on the way home from work", "Remind me to buy milk.", CleanupValidationFailure.contentOverlap),
        ("can you find that article about the quarterly report and send it to me", "Send it to me.", CleanupValidationFailure.contentOverlap),
        ("i think we should ship the new version on friday and then we can tell the customers about it", "I think we should ship.", CleanupValidationFailure.contentOverlap),
        ("scratch that send the invoice to sarah instead of the whole finance team today", "Send the invoice to Sarah.", CleanupValidationFailure.contentOverlap),
        ("we need to review the budget and the launch plan with the whole team before friday, actually let's do it monday", "Let's do it Monday.", CleanupValidationFailure.contentOverlap),
        ("send the budget and the launch plan to the whole team, actually just to sarah", "Just to Sarah.", CleanupValidationFailure.contentOverlap),
        ("please tell the team the budget review moved so we will have to wait until monday", "Until Monday.", CleanupValidationFailure.contentOverlap),
        ("the team wants to delay the launch until march but i would rather we ship", "We ship.", CleanupValidationFailure.contentOverlap),
        ("tell sarah the launch plan and the budget are ready for review, sorry for the delay", "For the delay.", CleanupValidationFailure.contentOverlap),
    ])
    func aTruncationWithoutASelfCorrectionIsRejected(example: (original: String, candidate: String, failure: CleanupValidationFailure)) {
        #expect(CleanupValidator.failure(candidate: example.candidate, original: example.original) == example.failure)
    }

    @Test(arguments: [
        ("ask cloud to review it and then ask cloud to merge it", "Ask Claude to review it and then ask Claude to merge it.", true),
    ])
    func replacedWordsCountWithMultiplicity(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("i am going home", "I'm going home.", true),
        ("we are ready", "We're ready.", true),
        ("you are late", "You're late.", true),
        ("i'm going home", "I am going home.", true),
    ])
    func pronounContractionsCompareAsTheirExpansions(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("i'd finished the report", "I had finished the report.", true),
    ])
    func aHadContractionStillPassesAsItsExpansion(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("send the notes to me", "Send the notes to you.", CleanupValidationFailure.speakerChanged),
        ("we should ship it", "We should ship it, we should.", CleanupValidationFailure.speakerChanged),
    ])
    func aChangedPersonIsRejected(example: (original: String, candidate: String, failure: CleanupValidationFailure)) {
        #expect(CleanupValidator.failure(candidate: example.candidate, original: example.original) == example.failure)
    }

    @Test(arguments: [
        ("i said tuesday, no wait, wednesday", "Wednesday.", true),
    ])
    func aSelfCorrectionMayDropAPronoun(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("yes, ship it on friday", "Yes, ship it on Friday.", true),
        ("no, do not delete the file", "No, do not delete the file.", true),
        ("of course we should ship it", "Of course we should ship it.", true),
    ])
    func anOpenerTheSpeakerSaidIsKept(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("of the course we should ship it", "Of course we should ship it.", CleanupValidationFailure.preamble),
    ])
    func anOpenerTheSpeakerSaidIsKeptReason(example: (original: String, candidate: String, failure: CleanupValidationFailure)) {
        #expect(CleanupValidator.failure(candidate: example.candidate, original: example.original) == example.failure)
    }

    @Test(arguments: [
        ("um yes ship it", "Yes, ship it.", true),
        ("so okay let's go", "Okay, let's go.", true),
        ("ok ship it", "Okay, ship it.", true),
    ])
    func fillersAndOkAreNotReplies(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("hear is the doc", "Here is the doc.", true),
    ])
    func hearBecameHereWithEverythingElseEqual(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("there is the doc", "Here is the doc.", CleanupValidationFailure.preamble),
    ])
    func hearBecameHereWithEverythingElseEqualReason(example: (original: String, candidate: String, failure: CleanupValidationFailure)) {
        #expect(CleanupValidator.failure(candidate: example.candidate, original: example.original) == example.failure)
    }

    @Test(arguments: [
        ("meet at 3 30", "Meet at 3:30.", true),
        ("meet at 3:30", "Meet at 3:30.", true),
    ])
    func aTimeColonIsNotAPreamble(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("会议在三点，记得带笔记", "会议在四点，记得带笔记", false),
        ("会议在三点，记得带笔记", "会议在三点，记得带笔记。", true),
    ])
    func cjkNumeralsCountAsDigits(example: (original: String, candidate: String, accepted: Bool)) {
        #expect((CleanupValidator.failure(candidate: example.candidate, original: example.original) == nil) == example.accepted)
    }

    @Test(arguments: [
        ("Don't, don’t.", ["don't", "don't"]),
        ("dogs' toys", ["dogs", "toys"]),
    ])
    func wordsKeepTheirApostrophes(example: (text: String, words: [String])) {
        #expect(CleanupValidator.words(example.text) == example.words)
    }
}

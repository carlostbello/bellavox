import Foundation
import Testing
@testable import LVText

@Suite struct FillerWordsTests {
    func clean(_ s: String, _ mode: FillerWords.Mode = .full) -> String { FillerWords.remove(from: s, mode: mode) }

    @Test func removesHesitationsAnywhere() {
        #expect(clean("I um think uh we should go") == "I think we should go")
        #expect(clean("Er, erm, hmm, ah, let's see") == "Let's see")
        #expect(clean("uh-huh that works") == "that works")
        #expect(clean("Uh-huh, that works") == "That works")
        #expect(clean("Uh huh, sounds good.") == "Sounds good.")
    }

    @Test func movesCapitalToNextWordAtSentenceStart() {
        #expect(clean("Um, so we shipped it.") == "So we shipped it.")
        #expect(clean("Done. Uh, next item.") == "Done. Next item.")
        // Lowercase filler mid-sentence does not capitalize.
        #expect(clean("we um shipped") == "we shipped")
        // Mixed-case words are never re-cased.
        #expect(clean("Um, iPhone sales rose") == "iPhone sales rose")
    }

    @Test func dropsDelimitingCommas() {
        #expect(clean("It was, like, huge.") == "It was huge.")
        #expect(clean("I think, um, we should ship.") == "I think we should ship.")
        #expect(clean("We should go, you know.") == "We should go.")
        #expect(clean("We should go, um.") == "We should go.")
    }

    @Test func keepsIntroductoryComma() {
        #expect(clean("So, um, we went home.") == "So, we went home.")
        #expect(clean("Yesterday, uh, it rained.") == "Yesterday, it rained.")
    }

    @Test func removesStandaloneFillerSentences() {
        #expect(clean("Done. Um. Next.") == "Done. Next.")
        #expect(clean("Um.") == "")
        #expect(clean("uh") == "")
    }

    @Test func parentheticalPhrasesNeedBoundariesOnBothSides() {
        #expect(clean("You know, it's fine.") == "It's fine.")
        #expect(clean("I mean, it works.") == "It works.")
        #expect(clean("Basically, we're done.") == "We're done.")
        #expect(clean("It is, actually, broken.") == "It is broken.")
        // Valid phrasing is preserved.
        #expect(clean("Do you know the answer?") == "Do you know the answer?")
        #expect(clean("You know the answer.") == "You know the answer.")
        #expect(clean("I mean it.") == "I mean it.")
        #expect(clean("What I mean is simple.") == "What I mean is simple.")
        #expect(clean("I like it a lot.") == "I like it a lot.")
        #expect(clean("It looks like rain.") == "It looks like rain.")
        #expect(clean("That's not actually true.") == "That's not actually true.")
        #expect(clean("It basically works.") == "It basically works.")
    }

    @Test func aLoneDiscourseWordIsContent() {
        #expect(clean("I mean.") == "I mean.")
        #expect(clean("Actually.") == "Actually.")
    }

    @Test func hedgesAfterPronounsAndVerbsOnly() {
        #expect(clean("It's kind of big.") == "It's big.")
        #expect(clean("I sort of agree.") == "I agree.")
        #expect(clean("It was kinda weird.") == "It was weird.")
        #expect(clean("What kind of car is it?") == "What kind of car is it?")
        #expect(clean("This sort of thing happens.") == "This sort of thing happens.")
        #expect(clean("A kind of magic.") == "A kind of magic.")
        #expect(clean("Some kind of error.") == "Some kind of error.")
        // A trailing hedge with nothing to modify stays.
        #expect(clean("I kind of.") == "I kind of.")
    }

    @Test func hesitationsOnlyModeKeepsDiscourseFillers() {
        #expect(clean("Um, it was, like, huge, you know.", .hesitationsOnly) == "It was, like, huge, you know.")
        #expect(clean("It's kind of big", .hesitationsOnly) == "It's kind of big")
    }

    @Test func handlesBracketsAndChains() {
        #expect(clean("We left (um) early.") == "We left early.")
        #expect(clean("Um, uh, so, like, okay.") == "So, okay.")
        #expect(clean("um um um hello") == "hello")
    }

    @Test func curlyApostrophesMatch() {
        #expect(clean("It’s kind of big.") == "It’s big.")
    }

    @Test func emptyInput() {
        #expect(clean("") == "")
        #expect(clean("   ") == "")
    }
}

@Suite struct FillerWordsTagQuestionTests {
    @Test func removedTagQuestionLeavesStatement() {
        #expect(FillerWords.remove(from: "It's hard to say, you know?") == "It's hard to say.")
        // A real question keeps its mark.
        #expect(FillerWords.remove(from: "Are you coming, um?") == "Are you coming?")
    }
}

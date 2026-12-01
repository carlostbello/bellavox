import Foundation
import Testing
@testable import LVText

@Suite struct TextPiecesTests {
    func roundTrip(_ s: String) -> String { TextPieces.render(TextPieces.tokenize(s)) }

    @Test func roundTripsOrdinaryText() {
        #expect(roundTrip("Hello, world. How are you?") == "Hello, world. How are you?")
        #expect(roundTrip("He said \"hi\" (twice) — then left...") == "He said \"hi\" (twice) — then left...")
        #expect(roundTrip("It's U.S. policy, e.g. this one.") == "It's U.S. policy, e.g. this one.")
        #expect(roundTrip("  spaced   out  ") == "spaced out")
        #expect(roundTrip("") == "")
    }

    @Test func splitsAttachedPunctuation() {
        let pieces = TextPieces.tokenize("(Um,")
        #expect(pieces.map(\.text) == ["(", "Um", ","])
        #expect(pieces[0].glueRight && !pieces[0].glueLeft)
        #expect(pieces[2].glueLeft)
        #expect(TextPieces.tokenize("wait...").map(\.text) == ["wait", "..."])
    }

    @Test func newlinesBecomePiecesAndRenderWithoutSpaces() {
        let pieces = TextPieces.tokenize("one\ntwo\n\n\n\nthree")
        #expect(pieces.filter(\.isNewline).count == 3)
        #expect(TextPieces.render([.word("a"), .newline, .bullet, .word("b")]) == "a\n- b")
        #expect(TextPieces.render([.word("a"), .newline, .newline]) == "a")
    }

    @Test func sentenceStartsSkipAbbreviations() {
        let pieces = TextPieces.tokenize("Dr. Smith left. then")
        // "Smith" follows "Dr." (abbreviation): not a sentence start. "then" follows "left.".
        #expect(!TextPieces.isSentenceStart(pieces, at: 2))
        #expect(TextPieces.isSentenceStart(pieces, at: 5))
        #expect(TextPieces.isSentenceStart(pieces, at: 0))
    }

    @Test func capitalizationHelpersRespectMixedCase() {
        #expect(TextPieces.capitalized("hello") == "Hello")
        #expect(TextPieces.capitalized("iPhone") == "iPhone")
        #expect(TextPieces.capitalized("3rd") == "3rd")
        #expect(TextPieces.decapitalized("How") == "how")
        #expect(TextPieces.decapitalized("NASA") == "NASA")
    }

    @Test func tidyResolvesPunctuationCollisions() {
        func tidy(_ s: String) -> String { TextPieces.render(TextPieces.tidy(TextPieces.tokenize(s))) }
        #expect(tidy("Hello,, world") == "Hello, world")
        #expect(tidy("Hello, . world") == "Hello. world")
        #expect(tidy("Really. ?") == "Really?")
        #expect(tidy(", leading comma") == "leading comma")
        #expect(tidy("Wait... .") == "Wait...")
        #expect(tidy("Note , : this") == "Note: this")
    }
}

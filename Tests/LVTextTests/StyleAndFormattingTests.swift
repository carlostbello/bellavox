import Foundation
import LVCore
import Testing
@testable import LVText

@Suite struct StyleAndFormattingTests {
    let rules = DeterministicRules()

    func apply(_ text: String, style: DictationStyle = .polished, fillers: Bool = true, formatting: Bool = true, _ dictionary: [DictionaryEntry] = []) -> String {
        rules.apply(text, context: RuleContext(dictionary: dictionary, style: style, removeFillers: fillers, spokenFormatting: formatting))
    }

    // MARK: Fillers

    @Test func removesStandaloneFillersAndTheirCommas() {
        #expect(apply("so, um, I think we should, uh, ship it") == "So, I think we should, ship it")
        #expect(apply("um hello there") == "Hello there")
        #expect(apply("we are done, uh.") == "We are done.")
        #expect(apply("Umm, erm, hmm let's go") == "Hmm let's go")
    }

    @Test func keepsWordsThatOnlyLookLikeFillers() {
        #expect(apply("the umbrella and uh-huh and summer") == "The umbrella and uh-huh and summer")
        #expect(apply("hmmm") == "Hmmm")
    }

    @Test func fillersStayWhenDisabled() {
        #expect(apply("um hello", fillers: false) == "Um hello")
    }

    // MARK: Spoken formatting

    @Test func newLineAndNewParagraph() {
        #expect(apply("first item new line second item") == "First item\nSecond item")
        #expect(apply("Dear Ana, new paragraph thanks for the notes. New line Bob") == "Dear Ana,\n\nThanks for the notes.\nBob")
        #expect(apply("new line hello new line") == "Hello")
    }

    @Test func formattingIsOffByDefaultAndWhenDisabled() {
        #expect(rules.apply("first new line second", context: RuleContext()) == "First new line second")
        #expect(apply("first new line second", formatting: false) == "First new line second")
        // "newline" as one word is a term, not a command.
        #expect(apply("print a newline character") == "Print a newline character")
    }

    // MARK: Styles

    @Test func casualDropsForcedCapitalAndFinalPeriod() {
        #expect(apply("sounds good to me.", style: .casual) == "sounds good to me")
        #expect(apply("really?", style: .casual) == "really?")
        #expect(apply("wait...", style: .casual) == "wait...")
    }

    @Test func notesBulletsEachSentence() {
        #expect(apply("buy milk. call the bank! renew passport", style: .notes) == "- Buy milk\n- Call the bank!\n- Renew passport")
        #expect(apply("one thing only", style: .notes) == "One thing only")
        #expect(apply("alpha new line beta", style: .notes) == "- Alpha\n- Beta")
    }

    @Test func verbatimOnlyAppliesVocabulary() {
        let dict = [DictionaryEntry(heard: "cooper netties", replacement: "Kubernetes")]
        #expect(apply("um deploy to cooper netties new line now.", style: .verbatim, dict) == "um deploy to Kubernetes new line now.")
    }

    // MARK: Vocabulary

    @Test func spellAsWithoutMisheardKeepsExistingCase() {
        let dict = [DictionaryEntry(heard: "", replacement: "iPhone"), DictionaryEntry(heard: "  ", replacement: "macOS")]
        #expect(apply("my iphone runs MACOS", dict) == "My iphone runs MACOS")
        #expect(apply("iphone first", dict) == "iphone first")
    }

    @Test func totalOnOddInput() {
        for text in ["", " , ", "um", "new line", "new paragraph new paragraph", ".", "um."] {
            for style in DictationStyle.allCases {
                _ = apply(text, style: style)
            }
        }
        #expect(apply("um.") == "")
    }
}

@Suite struct WordDiffTests {
    @Test func identicalTextIsOneSameRun() {
        #expect(WordDiff.diff("a b c", "a  b c") == [WordDiff.Run(kind: .same, text: "a b c")])
        #expect(WordDiff.diff("", "") == [])
    }

    @Test func marksRemovedAndAddedWords() {
        let runs = WordDiff.diff("um so we ship it tomorrow", "So we ship it tomorrow.")
        #expect(runs == [
            WordDiff.Run(kind: .removed, text: "um so"),
            WordDiff.Run(kind: .added, text: "So"),
            WordDiff.Run(kind: .same, text: "we ship it"),
            WordDiff.Run(kind: .removed, text: "tomorrow"),
            WordDiff.Run(kind: .added, text: "tomorrow."),
        ])
    }

    @Test func wordCount() {
        #expect(WordDiff.wordCount("  one two\nthree ") == 3)
        #expect(WordDiff.wordCount("") == 0)
    }
}

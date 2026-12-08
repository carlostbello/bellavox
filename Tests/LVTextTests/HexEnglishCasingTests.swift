// Reference cases from anomalyco/hex at 7a69efd.
import Testing
@testable import LVText

@Suite struct HexEnglishCasingTests {
    @Test(arguments: [
        ("of the other images. and the canvas UI", "of the other images. And the canvas UI"),
        ("does that make sense? really", "does that make sense? Really"),
        ("check the header. at the top", "check the header. At the top"),
        ("keep the fallback. for safety", "keep the fallback. For safety"),
        ("ship the patch. when it passes", "ship the patch. When it passes"),
        ("did that fail? too", "did that fail? Too"),
        ("great job! don't touch it", "great job! Don't touch it"),
        ("it passed. it's green now.", "it passed. It's green now."),
        ("first line.\nsecond line.", "first line.\nSecond line."),
        ("he said \"stop.\" then left", "he said \"stop.\" Then left"),
    ])
    func capitalizesLowercaseWordsAfterSentenceTerminators(example: (heard: String, expected: String)) {
        #expect(EnglishCasing.apply(example.heard) == example.expected)
        #expect(EnglishCasing.apply(example.expected) == example.expected)
    }

    @Test(arguments: [
        "Use e.g. foo and i.e. bar.",
        "Bring apples, pears, etc. and oranges.",
        "Compare a vs. b and c v. d.",
        "Ask Dr. smith and Mr. jones or Ms. lee and Prof. clark.",
        "Meet at 10 a.m. tomorrow or 2 p.m. on Friday.",
        "Check Fig. two, No. five, approx. ten, Dept. six, Inc. and Ltd. or Corp. filings.",
        "Born in Jan. or Feb. or Sept. or Dec. last year.",
        "Wait... and then check again.",
        "Hmm\u{2026} maybe tomorrow.",
        "Check version 1. iOS is ready.",
        "Ship the build. macOS stays fast.",
        "Test the client. gRPC and eBay work.",
        "Inspect foo.rs bar and baz.ts qux.",
        "Done. foo.rs is clean.",
        "Done. anoma.ly/hex is live.",
        "Done. https://a.b/c works.",
        "Done. v2.3 shipped.",
        "Done. --flag works.",
        "Done. npm install passed.",
        "Done. git status is clean.",
        "1. first list item",
        "Run `done. and` now.",
    ])
    func sentenceCapitalizerSkipsAbbreviationsEllipsesBrandsPathsAndCode(text: String) {
        #expect(EnglishCasing.apply(text) == text)
    }

    @Test(arguments: [
        ("yeah i don't know", "yeah I don't know"),
        ("i didn't know that", "I didn't know that"),
        ("i'm sure i'll see what i've missed and i'd fix it", "I'm sure I'll see what I've missed and I'd fix it"),
        ("i\u{2019}m ready and i\u{2019}ll go", "I\u{2019}m ready and I\u{2019}ll go"),
        ("wait, am i muted?", "wait, am I muted?"),
        ("(i think so)", "(I think so)"),
    ])
    func recasesStandaloneEnglishPronounIAndContractionsSafely(example: (heard: String, expected: String)) {
        #expect(EnglishCasing.apply(example.heard) == example.expected)
        #expect(EnglishCasing.apply(example.expected) == example.expected)
    }

    @Test(arguments: [
        "for i in range",
        "let i = 0",
        "var i = 1",
        "int i = 0;",
        "const i = 2",
        "check arr[i] and matrix[i][j]",
        "pass -i to grep",
        "when i = 0 or i == 1 or i < 10 or i > 0",
        "increment i++ or i-- or i += 1",
        "open a/i/b and foo.i",
        "check `i` and `for i in xs`",
        "char 'i' in ASCII",
        "(i) first clause, (ii) second clause",
        "i. first roman item",
        "object { i: 0 }",
        "say i'",
    ])
    func recasesStandaloneEnglishPronounIAndContractionsSafelyUntouched(text: String) {
        #expect(EnglishCasing.apply(text) == text)
    }

    @Test(arguments: [
        ("could be nicer And sort of clean", "could be nicer and sort of clean"),
        ("slopped up With agents today", "slopped up with agents today"),
        ("swarms and Just wanted to check", "swarms and just wanted to check"),
        ("plan for Maybe you can help", "plan for maybe you can help"),
        ("talking About OpenCode With the team", "talking about OpenCode with the team"),
        ("I Just wanted to ask", "I just wanted to ask"),
        ("done. and Just wanted to check With them", "done. And just wanted to check with them"),
    ])
    func lowercasesMidSentenceStrayContinuationCapitalsWithoutTouchingBoundariesOrNames(example: (heard: String, expected: String)) {
        #expect(EnglishCasing.apply(example.heard) == example.expected)
        #expect(EnglishCasing.apply(example.expected) == example.expected)
    }

    @Test(arguments: [
        "that for them Are we supposed to wait",
        "check the math Do we use floats",
        "bugs or issues Is anyone looking",
        "nothing in here There's an extra file",
        "look at this What do you think",
        "we ship on Monday with OpenCode",
        "watched Gone With the Wind yesterday",
        "built on Ruby On Rails today",
        "watched In Bruges last night",
        "read Into the Wild on vacation",
        "Note: With this flag enabled it passes",
    ])
    func lowercasesMidSentenceStrayContinuationCapitalsWithoutTouchingBoundariesOrNamesUntouched(text: String) {
        #expect(EnglishCasing.apply(text) == text)
    }

    @Test func protectsActiveVocabulary() {
        #expect(EnglishCasing.apply("run Just build in the repo", protectedTerms: ["Just"]) == "run Just build in the repo")
    }
}

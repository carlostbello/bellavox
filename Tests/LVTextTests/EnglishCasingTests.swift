import Testing
@testable import LVText

@Suite struct EnglishCasingTests {
    @Test(arguments: [
        ("yeah i don't know. and the canvas UI could be nicer And sort of clean",
         "yeah I don't know. And the canvas UI could be nicer and sort of clean"),
        ("use approx. ten lb. for this. we agree.", "use approx. ten lb. for this. We agree."),
        ("use e.g. alpha at 4 p.m. today. then stop.", "use e.g. alpha at 4 p.m. today. Then stop."),
        ("done. npm install. git status --short. cargo check --workspace. pytest runs tests.",
         "done. npm install. git status --short. cargo check --workspace. pytest runs tests."),
        ("let i = 0. i think for i in items is fine", "let i = 0. I think for i in items is fine"),
        ("i. first\n(ii) enumerate; use (i) here.", "i. first\n(ii) enumerate; use (i) here."),
        ("we watched In Bruges. and read Into the Wild.", "we watched In Bruges. And read Into the Wild."),
        ("well for Maybe you it works. and Just do it.", "well for maybe you it works. And just do it."),
        ("i saw `use i here` last night. now it works.", "I saw `use i here` last night. Now it works."),
        ("start\n```swift\nprint(i)\nlet i = 5\n```\nkeep the original line",
         "start\n```swift\nprint(i)\nlet i = 5\n```\nkeep the original line"),
        ("use https://example.test/i? then go.", "use https://example.test/i? then go."),
    ])
    func repairsProseAndKeepsCodeAndNames(example: (String, String)) {
        #expect(EnglishCasing.apply(example.0) == example.1)
    }

    @Test func protectsCapitalizedVocabulary() {
        #expect(EnglishCasing.apply("we discussed Just enough", protectedTerms: ["Just"]) == "we discussed Just enough")
    }
}

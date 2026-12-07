import Testing
@testable import LVText

@Suite struct FillerWordsTests {
    @Test(arguments: [
        ("So, um, we should go.", "So, we should go."),
        ("I think uh we should go.", "I think we should go."),
        ("I think, um.", "I think."),
        ("Well umm... maybe", "Well maybe"),
        ("It was, er, erm, fine", "It was, fine"),
        ("Done, uh", "Done"),
        ("(um, aside)", "(aside)"),
        ("Um, so I think", "So I think"),
        ("Hello. Uh, we left. Ah. Then", "Hello. We left. Then"),
        ("Uh, um, okay", "Okay"),
        ("First line.\nUm, second", "First line.\nSecond"),
        ("one um\ntwo", "one\ntwo"),
        ("Um.", ""),
    ])
    func removesWholeHesitationsWithTheirPunctuation(example: (String, String)) {
        #expect(FillerWords.remove(from: example.0) == example.1)
    }

    @Test(arguments: [
        "It was kind of you", "the ER doctor", "to err is human", "uh-uh", "Uh-huh, it works",
        "The umbrella is ahead of the error.", "drum, Ahab, ermine", "UM is a university.",
        "It was, like, huge, you know.", "It’s kind of big.", "I sort of agree.",
        "Basically, we're done.", "I mean, it works.", "Hmm. Ahh, okay.",
    ])
    func leavesIdiomsAcronymsDiscourseWordsAndHyphenatedReplies(text: String) {
        #expect(FillerWords.remove(from: text) == text)
    }
}

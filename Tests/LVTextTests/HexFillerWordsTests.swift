// Reference cases from anomalyco/hex at 7a69efd.
import LVCore
import Testing
@testable import LVText

@Suite struct HexFillerWordsTests {
    @Test(arguments: [
        (true, "Please send the draft."),
        (false, "Um, please send the draft."),
    ])
    func onlyEnabledDictationsStripTheirFillers(example: (enabled: Bool, expected: String)) {
        let output = DictationOutputSettings(removeFillerWords: example.enabled)
        let context = RuleContext(output: output)
        #expect(DictationPipeline().apply("Um, please send the draft.", context: context) == example.expected)
    }

    @Test(arguments: [
        ("So, um, we should go.", "So, we should go."),
        ("I think uh we should go.", "I think we should go."),
        ("I think, um.", "I think."),
        ("Well umm... maybe", "Well maybe"),
        ("It was, er, erm, fine", "It was, fine"),
        ("Done, uh", "Done"),
        ("(um, aside)", "(aside)"),
    ])
    func fillersLeaveWithTheirCommasAndSpaces(example: (heard: String, expected: String)) {
        #expect(FillerWords.remove(from: example.heard) == example.expected)
    }

    @Test(arguments: [
        ("Um, so I think", "So I think"),
        ("Hello. Uh, we left. Ah. Then", "Hello. We left. Then"),
        ("Uh, um, okay", "Okay"),
    ])
    func aFillerThatStartedASentenceHandsOnItsCapital(example: (heard: String, expected: String)) {
        #expect(FillerWords.remove(from: example.heard) == example.expected)
    }

    @Test(arguments: [
        ("First line.\nUm, second", "First line.\nSecond"),
        ("one um\ntwo", "one\ntwo"),
    ])
    func lineBreaksAreKept(example: (heard: String, expected: String)) {
        #expect(FillerWords.remove(from: example.heard) == example.expected)
    }

    @Test(arguments: [
        "The umbrella is ahead of the error.",
        "Uhura said uh-huh.",
        "Take him to the ER.",
        "UM is a university.",
        "drum, Ahab, ermine",
        "Plain text, nothing to do.",
        "",
    ])
    func otherWordsAreLeftAlone(text: String) {
        #expect(FillerWords.remove(from: text) == text)
    }
}

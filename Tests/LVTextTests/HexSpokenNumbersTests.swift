// Shared number cases from anomalyco/hex at 7a69efd, cleanup/v2/itn_tests.rs.
import Testing
@testable import LVText

@Suite struct HexSpokenNumbersTests {
    @Test(arguments: [
        ("twenty four hundred", "2400"),
        ("two hundred fifty", "250"),
        ("one thousand two hundred", "1200"),
        ("forty two", "42"),
        ("three point five", "3.5"),
        ("zero point zero five", "0.05"),
        ("five hundred dollars", "$500"),
        ("forty two dollars and fifty cents", "$42.50"),
        ("twenty euros", "€20"),
        ("eighty pounds", "£80"),
        ("twenty percent", "20%"),
        ("three point five percent", "3.5%"),
        ("nine o'clock", "9:00"),
        ("twenty first", "21st"),
        ("ninth", "9th"),
        ("fifty k", "50k"),
        ("twenty oh four", "2004"),
        ("three billion dollars", "$3,000,000,000"),
    ])
    func numbersAreWrittenAsDigits(example: (spoken: String, written: String)) {
        let options = SpokenNumbers.Options(convertSmallStandalone: true)
        #expect(SpokenNumbers.normalize(example.spoken, options: options) == example.written)
    }

    @Test(arguments: ["hello world", "foo dollars", "two two hundred", "hundred hundred", String(repeating: "9", count: 45) + " dollars"])
    func aNumberItDoesNotRecogniseStaysAsHeard(spoken: String) {
        #expect(SpokenNumbers.normalize(spoken) == spoken)
    }

    @Test(arguments: [("(two hundred fifty dollars),", "($250),"), ("hello,", "hello,")])
    func thePunctuationAroundASpanStaysWithIt(example: (spoken: String, written: String)) {
        #expect(SpokenNumbers.normalize(example.spoken) == example.written)
    }

    @Test(arguments: [("twenty one", "21"), ("twenty thirty pm", "twenty thirty pm")])
    func numberAndInvalidClockRemainDistinct(example: (spoken: String, written: String)) {
        #expect(SpokenNumbers.normalize(example.spoken) == example.written)
    }

    @Test(arguments: ["twenty twenty six", "nineteen forty five", "twenty twenty"])
    func spokenYearsAreNotClocksWithoutAnchors(spoken: String) {
        #expect(!SpokenNumbers.normalize(spoken).contains(":"))
    }
}

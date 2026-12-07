import Foundation
import Testing
@testable import LVText

@Suite struct SpokenNumbersTests {
    func num(_ s: String, _ options: SpokenNumbers.Options = .init()) -> String { SpokenNumbers.normalize(s, options: options) }

    @Test func cardinals() {
        #expect(num("twenty five people") == "25 people")
        #expect(num("twenty-five people") == "25 people")
        #expect(num("one hundred and five") == "105")
        #expect(num("three hundred twelve") == "312")
        #expect(num("two thousand twenty four") == "2024")
        #expect(num("fifty thousand") == "50,000")
        #expect(num("one million two hundred thousand") == "1,200,000")
        #expect(num("fifteen hundred") == "1500")
        #expect(num("eleven players") == "11 players")
        #expect(num("ten") == "10")
    }

    @Test func decimals() {
        #expect(num("three point one four") == "3.14")
        #expect(num("zero point five") == "0.5")
        #expect(num("version two point oh") == "version two point oh")
    }

    @Test func ordinals() {
        #expect(num("the twenty first century") == "the 21st century")
        #expect(num("my thirty second birthday") == "my 32nd birthday")
        #expect(num("the tenth time") == "the 10th time")
        #expect(num("the eleventh hour") == "the 11th hour")
        #expect(num("one hundredth") == "100th")
        #expect(num("twenty third") == "23rd")
        #expect(num("June first") == "June 1st")
        #expect(num("March twenty second") == "March 22nd")
    }

    @Test func idiomsAreProtected() {
        #expect(num("one of them") == "one of them")
        #expect(num("two of us") == "two of us")
        #expect(num("first of all") == "first of all")
        #expect(num("at first") == "at first")
        #expect(num("no one knows") == "no one knows")
        #expect(num("a hundred times") == "a hundred times")
        #expect(num("a thousand thanks") == "a thousand thanks")
        #expect(num("one second please") == "one second please")
        #expect(num("we march first") == "we march first")
        #expect(num("nine to five") == "nine to five")
    }

    @Test func smallStandaloneOption() {
        let options = SpokenNumbers.Options(convertSmallStandalone: true)
        #expect(num("five apples", options) == "5 apples")
        #expect(num("first place", options) == "1st place")
    }

    @Test func percentages() {
        #expect(num("fifty percent") == "50%")
        #expect(num("five percent") == "5%")
        #expect(num("twelve per cent") == "12%")
        #expect(num("a hundred percent") == "100%")
        #expect(num("a hundred percent", .init(convertAHundredPercent: false)) == "a hundred percent")
        #expect(num("one hundred percent") == "100%")
        #expect(num("25 percent") == "25%")
        #expect(num("ten point five percent") == "10.5%")
    }

    @Test func currency() {
        #expect(num("twenty dollars") == "$20")
        #expect(num("five dollars") == "$5")
        #expect(num("one dollar") == "$1")
        #expect(num("twenty dollars and fifty cents") == "$20.50")
        #expect(num("two dollars and five cents") == "$2.05")
        #expect(num("a hundred bucks") == "$100")
        #expect(num("thirty euros") == "€30")
        #expect(num("five million dollars") == "$5,000,000")
        #expect(num("40 dollars") == "$40")
        #expect(num("twenty five cents") == "25 cents")
    }

    @Test func times() {
        #expect(num("meet at three thirty") == "meet at 3:30")
        #expect(num("at ten fifteen") == "at 10:15")
        #expect(num("by nine oh five") == "by 9:05")
        #expect(num("three thirty pm") == "3:30 PM")
        #expect(num("three pm") == "3 PM")
        #expect(num("leave at seven a.m. tomorrow") == "leave at 7 AM tomorrow")
        #expect(num("it ends at five p.m.") == "it ends at 5 PM.")
        #expect(num("it's twelve forty five") == "it's 12:45")
        // Not a time without context.
        #expect(num("I have two twenty dollar bills") == "I have two $20 bills")
    }

    @Test func years() {
        #expect(num("in nineteen eighty four") == "in 1984")
        #expect(num("twenty twenty four") == "2024")
        #expect(num("twenty oh five") == "2005")
        #expect(num("twenty ten") == "2010")
        #expect(num("nineteen hundred") == "1900")
    }

    @Test func leavesCountOffsAndAmbiguousYearsAlone() {
        #expect(num("fifteen twenty people") == "fifteen twenty people")
        #expect(num("we saw twenty twenty four people") == "we saw twenty twenty four people")
        #expect(num("one two three go") == "one two three go")
        #expect(num("one two three go", .init(convertSmallStandalone: true)) == "one two three go")
        #expect(num("since nineteen eighty four it has changed") == "since nineteen eighty four it has changed")
        #expect(num("in nineteen eighty four") == "in 1984")
    }

    @Test func digitRuns() {
        #expect(num("call five five five one two three four") == "call 5551234")
        #expect(num("code one two three") == "code 123")
        #expect(num("one two") == "one two")
    }

    @Test func formattingHelpers() {
        #expect(SpokenNumbers.format(9_999) == "9999")
        #expect(SpokenNumbers.format(10_000) == "10,000")
        #expect(SpokenNumbers.format(1_234_567) == "1,234,567")
        #expect(SpokenNumbers.ordinalSuffix(1) == "st")
        #expect(SpokenNumbers.ordinalSuffix(12) == "th")
        #expect(SpokenNumbers.ordinalSuffix(112) == "th")
        #expect(SpokenNumbers.ordinalSuffix(22) == "nd")
        #expect(SpokenNumbers.ordinalSuffix(103) == "rd")
    }

    @Test func preservesSurroundingPunctuationAndCase() {
        #expect(num("Twenty five people came, right?") == "25 people came, right?")
        #expect(num("(twenty dollars)") == "($20)")
        #expect(num("") == "")
    }
}

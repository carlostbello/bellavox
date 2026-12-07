// Reference cases from anomalyco/hex at 7a69efd.
import Testing
@testable import LVText

@Suite struct HexSpokenFormattingTests {
    @Test(arguments: [
        ("quote weekly sync unquote", "\"weekly sync\""),
        ("They said quote, check the parser. Unquote.", "They said \"check the parser.\""),
        ("quote: Parser ready end quote.", "\"Parser ready\"."),
        ("quote, Parser ready, unquote,", "\"Parser ready\","),
        ("quote Parser ready. end quote.", "\"Parser ready.\""),
        ("quote are you ready? End quote.", "\"are you ready?\""),
        ("quote stop! Unquote.", "\"stop!\""),
        ("Quote weekly sync end quote.", "\"weekly sync\"."),
        ("Give me a quote before the end quote please", "Give me a quote before the end quote please"),
        ("self-quote hello unquote", "self-quote hello unquote"),
        ("single-quote foo unquote", "single-quote foo unquote"),
        ("Send me a quote. Don't unquote that string.", "Send me a quote. Don't unquote that string."),
        ("quote hello\nworld unquote", "quote hello\nworld unquote"),
        ("quote hello.\rEnd quote.", "quote hello.\rEnd quote."),
        ("quote hello end\rquote", "quote hello end\rquote"),
        ("quote hello. A new sentence unquote", "quote hello. A new sentence unquote"),
        ("quote", "quote"),
        ("quote unquote", "quote unquote"),
        ("quote end quote", "quote end quote"),
        ("quote one two three four five six seven eight nine ten eleven twelve thirteen unquote",
         "quote one two three four five six seven eight nine ten eleven twelve thirteen unquote"),
        ("quote one two three four five six seven eight nine ten eleven twelve unquote",
         "\"one two three four five six seven eight nine ten eleven twelve\""),
    ])
    func pairedQuotesAreBounded(example: (heard: String, expected: String)) {
        #expect(SpokenFormatting.apply(example.heard) == example.expected)
    }

    @Test(arguments: [
        ("Hello. New line. Next", "Hello.\nNext"),
        ("One. New paragraph. Two.", "One.\n\nTwo."),
        ("one, line break, two", "one\ntwo"),
        ("a NEW LINE new line b", "a\n\nb"),
    ])
    func breaksReplaceTheirPhrasesAndThePunctuationAroundThem(example: (heard: String, expected: String)) {
        #expect(SpokenFormatting.apply(example.heard) == example.expected)
    }

    @Test(arguments: [
        ("He said open quote hi close quote.", "He said \"hi\"."),
        ("He said, Open quote, hello, close quote, and left.", "He said, \"hello\", and left."),
        ("open quote yes close quote then", "\"yes\" then"),
    ])
    func quotesBecomeQuotationMarks(example: (heard: String, expected: String)) {
        #expect(SpokenFormatting.apply(example.heard) == example.expected)
    }

    @Test(arguments: [
        ("He said quote hello unquote.", "He said \"hello\"."),
        ("Quote, something, unquote, and more", "\"something\", and more"),
        ("open quote a close quote and quote b unquote", "\"a\" and \"b\""),
        ("Can I get a quote for this", "Can I get a quote for this"),
        ("quote unquote experts", "quote unquote experts"),
        ("an unquote alone", "an unquote alone"),
        ("quotes and quoted text unquoted", "quotes and quoted text unquoted"),
    ])
    func quoteUnquoteBecomesQuotationMarks(example: (heard: String, expected: String)) {
        #expect(SpokenFormatting.apply(example.heard) == example.expected)
    }

    @Test(arguments: [
        ("The newline character", "The newline character"),
        ("a new liner", "a new liner"),
        ("renew line items", "renew line items"),
        ("line breaker", "line breaker"),
        ("open quotes", "open quotes"),
        ("Plain text, nothing to do.", "Plain text, nothing to do."),
        ("", ""),
    ])
    func otherWordsAreLeftAloneByFormatting(example: (heard: String, expected: String)) {
        #expect(SpokenFormatting.apply(example.heard) == example.expected)
    }

    @Test(arguments: [
        ("hashtag release", "#release"),
        ("my underscore variable", "my_variable"),
        ("done comma thanks", "done, thanks"),
        ("tag it hash sign release", "tag it #release"),
        ("mail me at sign home", "mail me @home"),
        ("well hyphen known", "well-known"),
        ("and slash or", "and/or"),
        ("one semicolon two", "one; two"),
        ("the list colon apples", "the list: apples"),
        ("Done, Comma, thanks.", "Done, thanks."),
        ("the list COLON.", "the list:"),
        ("a comma comma b", "a,, b"),
    ])
    func symbolsJoinTheirNeighbours(example: (heard: String, expected: String)) {
        #expect(SpokenFormatting.apply(example.heard) == example.expected)
    }

    @Test(arguments: [
        ("commas", "commas"),
        ("slashed prices", "slashed prices"),
        ("hashtags everywhere", "hashtags everywhere"),
        ("a hash browns sign", "a hash browns sign"),
        ("the colonel", "the colonel"),
        ("he fell into a coma", "he fell into a coma"),
        ("Plain text, nothing to do.", "Plain text, nothing to do."),
        ("", ""),
    ])
    func otherWordsAreLeftAloneBySymbols(example: (heard: String, expected: String)) {
        #expect(SpokenFormatting.apply(example.heard) == example.expected)
    }
}

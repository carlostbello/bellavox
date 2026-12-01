import Foundation
import Testing
@testable import LVText

@Suite struct SpokenFormattingTests {
    func fmt(_ s: String) -> String { SpokenFormatting.apply(s) }

    @Test func punctuationCommands() {
        #expect(fmt("hello comma how are you question mark") == "hello, how are you?")
        #expect(fmt("that is great exclamation point") == "that is great!")
        #expect(fmt("that is great exclamation mark") == "that is great!")
        #expect(fmt("done period next") == "done. Next")
        #expect(fmt("done full stop next") == "done. Next")
        #expect(fmt("items colon apples semicolon pears") == "items: apples; pears")
        #expect(fmt("wait ellipsis") == "wait...")
        #expect(fmt("wait dot dot dot") == "wait...")
    }

    @Test func lineBreaksAndCapitalization() {
        #expect(fmt("dear team new line thanks") == "dear team\nThanks")
        #expect(fmt("first part new paragraph second part") == "first part\n\nSecond part")
        #expect(fmt("one newline two") == "one\nTwo")
        #expect(fmt("Hello. New line. How are you") == "Hello.\nHow are you")
    }

    @Test func bullets() {
        #expect(fmt("bullet point milk bullet point eggs") == "- Milk\n- Eggs")
        #expect(fmt("shopping list colon bullet point milk new bullet eggs") == "shopping list:\n- Milk\n- Eggs")
    }

    @Test func bracketsAndQuotes() {
        #expect(fmt("call me open paren maybe close paren") == "call me (maybe)")
        #expect(fmt("call me left paren maybe right paren") == "call me (maybe)")
        #expect(fmt("he said open quote hello close quote") == "he said \"hello\"")
        #expect(fmt("array open bracket zero close bracket") == "array [zero]")
    }

    @Test func symbols() {
        #expect(fmt("email john at sign example dot com") == "email john@example.com")
        #expect(fmt("follow hashtag swift") == "follow #swift")
        #expect(fmt("and slash or") == "and/or")
        #expect(fmt("well hyphen known") == "well-known")
        #expect(fmt("pause dash then go") == "pause - then go")
        #expect(fmt("so em dash then") == "so—then")
        #expect(fmt("snake underscore case") == "snake_case")
        #expect(fmt("rock ampersand roll") == "rock & roll")
        #expect(fmt("fifty percent sign") == "fifty%")
        #expect(fmt("cost dollar sign five") == "cost $five")
        // Symbol commands keep the recognizer's sentence punctuation.
        #expect(fmt("Email me at john at sign gmail dot com?") == "Email me at john@gmail.com?")
        #expect(fmt("Call me (maybe) close paren.") == "Call me (maybe)).")
    }

    @Test func replacesRecognizerPunctuationAroundCommands() {
        #expect(fmt("Hello, comma, how are you.") == "Hello, how are you.")
        #expect(fmt("Is it ready? Question mark.") == "Is it ready?")
        #expect(fmt("Send it now. Period.") == "Send it now.")
        // The recognizer guessed a sentence break and capitalized a function word.
        #expect(fmt("Hello. Comma. How are you") == "Hello, how are you")
    }

    @Test func leavesWordsInNonCommandContexts() {
        #expect(fmt("the trial period ends friday") == "the trial period ends friday")
        #expect(fmt("add a comma here") == "add a comma here")
        #expect(fmt("a new line of products") == "a new line of products")
        #expect(fmt("put a question mark there") == "put a question mark there")
        #expect(fmt("that is a comma splice") == "that is a comma splice")
        #expect(fmt("colon cancer screening") == "colon cancer screening")
        #expect(fmt("check the dashboard") == "check the dashboard")
        #expect(fmt("the period of time") == "the period of time")
    }

    @Test func caseInsensitiveCommands() {
        #expect(fmt("Hi there New Line bye") == "Hi there\nBye")
        #expect(fmt("Really Question Mark") == "Really?")
    }

    @Test func emptyAndCommandOnly() {
        #expect(fmt("") == "")
        #expect(fmt("new line") == "")
        #expect(fmt("comma") == "")
    }
}

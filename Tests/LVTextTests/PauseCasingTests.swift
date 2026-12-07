import Testing
@testable import LVText

/// Cases ported from Hex src/transcription/engine/pause_casing.rs tests.
@Suite struct PauseCasingTests {
    private func joinAt(_ previous: String, _ next: String) -> String {
        var previous = previous
        let next = PauseCasing.join(previous: &previous, next: next)
        return previous + " " + next
    }

    @Test(arguments: [
        ("along the lines that they", "No longer allow it.", "along the lines that they no longer allow it."),
        ("let someone know", "In the right place.", "let someone know in the right place."),
        ("maybe store", "These best practices.", "maybe store these best practices."),
        ("comparing to the phone", "Various other things.", "comparing to the phone various other things."),
        ("the big plan for", "Maybe you should.", "the big plan for maybe you should."),
        ("and then he said", "How will that work?", "and then he said how will that work?"),
        ("he told me", "It's fine.", "he told me it's fine."),
    ])
    func ordinaryWordStartedMidSentenceLosesItsCapital(previous: String, next: String, joined: String) {
        #expect(joinAt(previous, next) == joined)
    }

    @Test(arguments: [
        ("finish the work.", "No longer needed.", "finish the work. No longer needed."),
        ("Is it done?", "No.", "Is it done? No."),
        ("we are done!", "Then we ship.", "we are done! Then we ship."),
        ("he said \"stop.\"", "Then left.", "he said \"stop.\" Then left."),
    ])
    func capitalAfterSentenceEndIsKept(previous: String, next: String, joined: String) {
        #expect(joinAt(previous, next) == joined)
    }

    @Test func capitalAfterNewLineIsKept() {
        var previous = "first line\n"
        #expect(PauseCasing.join(previous: &previous, next: "Second line") == "Second line")
    }

    @Test(arguments: [
        ("we should probably do.", "Onboarding audits every so often.", "we should probably do onboarding audits every so often."),
        ("so it can easily.", "Audit that once in a while.", "so it can easily audit that once in a while."),
        ("that I think the old library got.", "named like this.", "that I think the old library got named like this."),
        ("send it to.", "the team first.", "send it to the team first."),
        ("ask about.", "my plan.", "ask about my plan."),
    ])
    func bogusPeriodAfterDanglingWordIsDropped(previous: String, next: String, joined: String) {
        #expect(joinAt(previous, next) == joined)
    }

    @Test(arguments: [
        ("I think we should.", "So let's start tomorrow.", "I think we should. So let's start tomorrow."),
        ("there are many opinions on this.", "So it would be good.", "there are many opinions on this. So it would be good."),
        ("I know he did.", "Wait for it.", "I know he did. Wait for it."),
        ("that is what it is.", "I agree.", "that is what it is. I agree."),
        ("we ship on Monday.", "Onboarding starts after.", "we ship on Monday. Onboarding starts after."),
    ])
    func realPeriodAfterDanglingWordIsKept(previous: String, next: String, joined: String) {
        #expect(joinAt(previous, next) == joined)
    }

    @Test(arguments: [
        ("we use etc.", "and more."),
        ("as in e.g.", "this one."),
        ("ask Mr.", "Smith about it."),
        ("and then.", "And then again."),
        ("he said \"do.\"", "Next."),
        ("we need 3.", "More items."),
    ])
    func periodsAfterAbbreviationsEllipsesAndQuotesAreNeverTouched(previous: String, next: String) {
        var joined = previous
        _ = PauseCasing.join(previous: &joined, next: next)
        #expect(joined == previous)
    }

    @Test func namesAcronymsCamelCaseAndIKeepTheirCapital() {
        for word in ["I", "I'm", "API", "URL", "PR", "OpenCode", "GitHub", "iOS",
                     "Monday", "Friday", "English", "Apple", "Rust", "September"] {
            var previous = "talk to"
            #expect(PauseCasing.join(previous: &previous, next: word + " now") == word + " now", "\(word)")
        }
        for word in ["No", "In", "Maybe", "These", "Various", "Onboarding", "Audit"] {
            var previous = "talk to"
            #expect(PauseCasing.join(previous: &previous, next: word) == word.lowercased(), "\(word)")
        }
        var previous = "talk to"
        #expect(PauseCasing.join(previous: &previous, next: "Alice", terms: ["Alice"]) == "Alice")
        previous = "talk to"
        #expect(PauseCasing.join(previous: &previous, next: "Onboarding", terms: ["Onboarding audits"]) == "Onboarding")
        previous = "talk to"
        #expect(PauseCasing.join(previous: &previous, next: "Alice") == "alice")
    }
}

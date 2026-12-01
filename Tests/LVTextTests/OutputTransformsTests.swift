import Foundation
import Testing
@testable import LVText

@Suite struct OutputTransformsTests {
    @Test func trimsTrailingStopPhrase() {
        #expect(OutputTransforms.trimStopPhrase("Send it now. Over and out.", phrase: "over and out") == "Send it now.")
        #expect(OutputTransforms.trimStopPhrase("send it now over and out", phrase: "over and out") == "send it now")
        #expect(OutputTransforms.trimStopPhrase("Send it now, over, and out!", phrase: "Over and out") == "Send it now")
        #expect(OutputTransforms.trimStopPhrase("Over and out.", phrase: "over and out") == "")
    }

    @Test func stopPhraseOnlyAtTheEnd() {
        let text = "Over and out is what pilots say."
        #expect(OutputTransforms.trimStopPhrase(text, phrase: "over and out") == text)
        #expect(OutputTransforms.trimStopPhrase("I'm left over and outside", phrase: "over and out") == "I'm left over and outside")
    }

    @Test func blankStopPhraseIsDisabled() {
        #expect(OutputTransforms.trimStopPhrase("hello there", phrase: "  ") == "hello there")
    }

    @Test func clipboardPhraseSubstitutesVerbatim() {
        let clip = "https://example.com/a?b=1\nline two"
        #expect(OutputTransforms.substituteClipboard("Here is the link: paste clipboard.", phrase: "paste clipboard", clipboard: clip)
            == "Here is the link: \(clip).")
        #expect(OutputTransforms.substituteClipboard("Paste Clipboard", phrase: "paste clipboard", clipboard: "x") == "x")
    }

    @Test func clipboardPhraseWithoutClipboardIsLeftAlone() {
        #expect(OutputTransforms.substituteClipboard("see paste clipboard", phrase: "paste clipboard", clipboard: nil) == "see paste clipboard")
        #expect(OutputTransforms.substituteClipboard("see paste clipboard", phrase: "paste clipboard", clipboard: "") == "see paste clipboard")
        #expect(OutputTransforms.substituteClipboard("see paste clipboard", phrase: "", clipboard: "x") == "see paste clipboard")
    }

    @Test func clipboardPhraseMatchesWholeWords() {
        #expect(OutputTransforms.containsPhrase("Please paste clipboard here", phrase: "paste clipboard"))
        #expect(!OutputTransforms.containsPhrase("toothpaste clipboards", phrase: "paste clipboard"))
        #expect(!OutputTransforms.containsPhrase("anything", phrase: ""))
    }

    @Test func signatureLine() {
        #expect(OutputTransforms.appendSignature("Thanks.", signature: "— Carlos") == "Thanks.\n\n— Carlos")
        #expect(OutputTransforms.appendSignature("Thanks.\n\n— Carlos", signature: "— Carlos") == "Thanks.\n\n— Carlos")
        #expect(OutputTransforms.appendSignature("Thanks.", signature: nil) == "Thanks.")
        #expect(OutputTransforms.appendSignature("Thanks.", signature: "   ") == "Thanks.")
        #expect(OutputTransforms.appendSignature("", signature: "Sig") == "")
    }

    @Test func protectedSpansRoundTrip() {
        var spans = ProtectedSpans()
        let a = spans.token(for: "Alpha", kind: .vocabulary)
        let b = spans.token(for: "line\nbreak", kind: .clipboard)
        #expect(a.count == 1 && b.count == 1 && a != b)
        #expect(spans.restore("x \(a) y \(b)") == "x Alpha y line\nbreak")
        #expect(!Character(a).isLetter && !Character(a).isWhitespace && !Character(a).isPunctuation)
        #expect(spans.lastCharacter(of: b).1 == .clipboard)
    }
}

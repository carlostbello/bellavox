// Reference cases from anomalyco/hex at 7a69efd.
import AppKit
import Foundation
import LVCore
import Testing
@testable import LVDelivery

@Suite struct HexPasteContinuationTests {
    @MainActor
    @Test func inputActivityRevisionInvalidatesContinuation() {
        let activity = PasteInputActivity()
        let revision = activity.revision
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
        #expect(activity.revision != revision)
    }

    @MainActor
    @Test func aPasteJoinsOnlyTheSessionThatMadeIt() async {
        let (delivery, pasteboard, focus, target) = makeDelivery()
        #expect(await delivery.deliver("Because if I don't do that,", job: JobID(), to: target, isCurrent: { true }) == .pasted)
        #expect(await delivery.deliver("And if you see it.", job: JobID(), to: target, isCurrent: { true }) == .pasted)
        #expect(pasteboard.transientWrites.last == " and if you see it.")
        focus.revision = 1
        #expect(await delivery.deliver("And if you see it.", job: JobID(), to: target, isCurrent: { true }) == .pasted)
        #expect(pasteboard.transientWrites.last == "And if you see it.")
    }

    @MainActor
    @Test func aStandalonePasteNeitherJoinsNorIsContinued() async {
        let (delivery, pasteboard, _, target) = makeDelivery()
        #expect(await delivery.deliver("earlier dictation", job: JobID(), to: target, isCurrent: { true }) == .pasted)
        #expect(await delivery.pasteLast("standalone text") == .pasted)
        #expect(pasteboard.transientWrites.last == "standalone text")

        for _ in 0..<2 {
            #expect(await delivery.deliver("next", job: JobID(), to: target, isCurrent: { true }) == .pasted)
            #expect(pasteboard.transientWrites.last == "next")
            #expect(await delivery.pasteLast("standalone text") == .pasted)
        }

        #expect(await delivery.deliver("earlier dictation", job: JobID(), to: target, isCurrent: { true }) == .pasted)
        #expect(await delivery.copyForRecovery("earlier dictation"))
        #expect(await delivery.deliver("next", job: JobID(), to: target, isCurrent: { true }) == .pasted)
        #expect(pasteboard.transientWrites.last == "next")
    }

    @MainActor
    private func makeDelivery() -> (PasteboardDelivery, FakePasteboard, FakeFocus, DeliveryTarget) {
        let pasteboard = FakePasteboard()
        let focus = FakeFocus()
        focus.revision = 0
        let target = DeliveryTarget(pid: 42, bundleID: "test.editor", launchDate: Date(timeIntervalSince1970: 1_000))
        let delivery = PasteboardDelivery(
            settings: AppSettings(pasteSettleMilliseconds: 0),
            pasteboard: pasteboard, focus: focus, poster: FakePoster(pasteboard: pasteboard), sleep: { _ in }
        )
        return (delivery, pasteboard, focus, target)
    }

    @Test(arguments: [
        ("Because if I don't do that,", "And if you see it.", " and if you see it."),
        ("And if you see it.", "well, that works.", " Well, that works."),
        ("Already spaced. ", "Next sentence.", "Next sentence."),
        ("Hello", ", world.", ", world."),
    ])
    func joinsContiguousDictationWithSentenceAwareSpacing(example: (previous: String, next: String, expected: String)) {
        #expect(PasteContinuation.join(previous: example.previous, next: example.next) == example.expected)
    }

    @Test(arguments: [
        ("Open", "GitHub next.", " GitHub next."),
        ("Message", "Slack now.", " Slack now."),
    ])
    func preservesLikelyProperNounsMidSentence(example: (previous: String, next: String, expected: String)) {
        #expect(PasteContinuation.join(previous: example.previous, next: example.next) == example.expected)
    }

    @Test(arguments: [
        ("帮我把这个功能", "合并到主分支", "合并到主分支"),
        ("完成了。", "接下来发版。", "接下来发版。"),
        ("完成了。", "well, ship it.", "Well, ship it."),
        ("帮我把这个", "PR merge 一下", " PR merge 一下"),
        ("帮我把 PR", "合并一下", " 合并一下"),
    ])
    func cjkContinuationsAvoidSpacesBetweenHanziAndRecognizeCjkStops(example: (previous: String, next: String, expected: String)) {
        #expect(PasteContinuation.join(previous: example.previous, next: example.next) == example.expected)
    }
}

import Foundation
import LVCore
import LVTestSupport
import Testing
@testable import LVDictation

/// Copy mode: the default when enhanced (Accessibility) mode is off or Accessibility is not
/// trusted. Dictation must work end to end without ever calling the paste path (no synthesized
/// keystrokes, no AX focus inspection), and the result must stay recoverable.
@Suite struct NoAccessibilityModeTests {
    /// Flips like a revoked grant: enhanced mode on, Accessibility later withdrawn.
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool
        init(_ value: Bool) { self.value = value }
        func set(_ v: Bool) { lock.lock(); value = v; lock.unlock() }
        var get: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    @Test func dictationCopiesInsteadOfPastingAndRecordsHistory() async {
        let h = Harness(autoPaste: { false })
        await h.dictate()
        await h.coordinator.awaitPendingWork()

        #expect(await h.delivery.delivered.isEmpty)          // paste path never touched
        #expect(await h.delivery.copied == ["HELLO WORLD"])
        #expect(await h.coordinator.state == .copied)
        let entries = await h.history.entries
        #expect(entries.map(\.outcome) == [DictationOutcomeCode.copied])
        #expect(await h.coordinator.lastResult?.finalText == "HELLO WORLD")
    }

    @Test func copyModeWorksWithoutAFrontmostTarget() async {
        // Copy mode does not need a paste target at all.
        let h = Harness(target: nil, autoPaste: { false })
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(await h.delivery.copied == ["HELLO WORLD"])
        #expect(await h.coordinator.state == .copied)
    }

    @Test func clipboardFailureHoldsAndKeepsResultRecoverable() async {
        let h = Harness(autoPaste: { false }, copySucceeds: false)
        await h.dictate()
        await h.coordinator.awaitPendingWork()

        #expect(await h.delivery.delivered.isEmpty)
        #expect(await h.coordinator.state == .held(.copyFailed))
        #expect(await h.history.entries.map(\.outcome) == [DictationOutcomeCode.held(.copyFailed)])
        #expect(await h.coordinator.lastResult?.finalText == "HELLO WORLD")
        #expect(await h.coordinator.hasRecoverableResult())
        // A later Copy Last retries the same text.
        await h.delivery.setCopySucceeds(true)
        #expect(await h.coordinator.copyLast())
        #expect(await h.coordinator.state == .copied)
    }

    @Test func pasteLastAndPickerPasteCopyInCopyMode() async {
        let h = Harness(autoPaste: { false })
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        await h.coordinator.dismiss()

        _ = await h.coordinator.pasteLast()
        _ = await h.coordinator.paste("earlier dictation")
        #expect(await h.delivery.delivered.isEmpty)
        #expect(await h.delivery.copied == ["HELLO WORLD", "HELLO WORLD", "earlier dictation"])
        #expect(await h.coordinator.state == .copied)
    }

    @Test func revokedAccessibilityFallsBackToCopy() async {
        let allowed = Flag(true)
        let h = Harness(autoPaste: { allowed.get })
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        #expect(await h.delivery.delivered.count == 1)       // enhanced: pasted

        allowed.set(false)                                   // grant withdrawn
        await h.dictate(start: 3, stop: 4)
        await h.coordinator.awaitPendingWork()
        #expect(await h.delivery.delivered.count == 1)       // never pasted again
        #expect(await h.delivery.copied == ["HELLO WORLD"])
        #expect(await h.coordinator.state == .copied)
    }

    @Test func manualStartStopAndCancelNeedNoHotkey() async {
        let h = Harness(autoPaste: { false })
        await h.coordinator.toggleManual()
        #expect(await h.coordinator.state.isRecording)
        await h.coordinator.cancelManual()
        await h.coordinator.awaitPendingWork()
        #expect(await h.coordinator.state == .idle)
        #expect(await h.delivery.copied.isEmpty)
        #expect(await h.history.entries.isEmpty)

        await h.coordinator.toggleManual()
        await h.coordinator.toggleManual()
        await h.coordinator.awaitPendingWork()
        #expect(await h.delivery.copied == ["HELLO WORLD"])
    }

    @Test func cancelManualDuringTranscriptionNeverCopies() async {
        let h = Harness(delayMilliseconds: 300, autoPaste: { false })
        await h.coordinator.toggleManual()
        await h.coordinator.toggleManual()
        #expect(await h.coordinator.state == .transcribing)
        await h.coordinator.cancelManual()
        await h.coordinator.awaitPendingWork()
        #expect(await h.delivery.copied.isEmpty)
        #expect(await h.delivery.delivered.isEmpty)
    }

    @Test func cancelManualWhenIdleIsANoOp() async {
        let h = Harness(autoPaste: { false })
        await h.coordinator.cancelManual()
        #expect(await h.coordinator.state == .idle)
    }

    @Test func copiedStateIsDismissable() async {
        let h = Harness(autoPaste: { false })
        await h.dictate()
        await h.coordinator.awaitPendingWork()
        await h.coordinator.dismiss()
        #expect(await h.coordinator.state == .idle)
    }

    /// Both the menu bar item and the Carbon `⌃⌥D` shortcut route through `toggleManual()`:
    /// verify full parity across hands-free recording state, clipboard failure recovery, missing
    /// speech model, and rapid start-while-transcribing superseding without touching paste/AX.
    @Test func shortcutAndMenuToggleManualParityInCopyMode() async {
        // 1. Missing model surfaces `.modelMissing` and records nothing.
        let missing = Harness(modelAvailable: false, autoPaste: { false })
        await missing.coordinator.toggleManual()
        #expect(await missing.coordinator.state == .modelMissing)
        #expect(await missing.delivery.copied.isEmpty)
        #expect(await missing.delivery.delivered.isEmpty)

        // 2. First press enters `.recording(mode: .handsFree, muted: false)`; second press stops and copies.
        let h = Harness(delayMilliseconds: 150, autoPaste: { false })
        await h.coordinator.toggleManual()
        #expect(await h.coordinator.state == .recording(mode: .handsFree, muted: false))
        await h.coordinator.toggleManual()
        #expect(await h.coordinator.state == .transcribing)

        // 3. Starting another dictation via `toggleManual()` while job 1 is transcribing supersedes
        //    job 1 (kept in history as `superseded`) and copies only job 2's final result.
        await h.scheduler.setASRResult(ASRResult(text: "second utterance", words: [], meanConfidence: 0.9))
        await h.coordinator.toggleManual()
        #expect(await h.coordinator.state == .recording(mode: .handsFree, muted: false))
        await h.coordinator.toggleManual()
        await h.coordinator.awaitPendingWork()

        #expect(await h.delivery.delivered.isEmpty)
        #expect(await h.delivery.copied == ["SECOND UTTERANCE"])
        #expect(await h.coordinator.state == .copied)
        let outcomes = await h.history.entries.map(\.outcome)
        #expect(outcomes.contains(DictationOutcomeCode.superseded))
        #expect(outcomes.contains(DictationOutcomeCode.copied))
        #expect(await h.coordinator.lastResult?.finalText == "SECOND UTTERANCE")
    }
}

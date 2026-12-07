import os
import Foundation
import LVCore

/// Guarded clipboard paste: pure ordering logic over `PasteboardAccess`, `FocusInspector` and
/// `KeystrokePoster` (docs/implementation-plan.md §3 invariant 4, neon.md §5).
///
/// Order:
/// 1. job fence (`isCurrent`) -> `.cancelled`
/// 2. empty text -> `.held(.emptyText)`
/// 3. target still running and frontmost (pid + launch date) -> else `.targetGone` / `.focusChanged`
/// 4. secure input on, or focused element is a secure text field -> `.held(.secureInput)`,
///    WITHOUT touching the clipboard
/// 5. focused element disabled or clearly non-editable -> `.held(.notEditable)`
///    (opaque trees: AXGroup/AXWindow/no value are allowed because the pid matched)
/// 6. Accessibility not trusted -> `.held(.noAccessibility)`
/// 7. Snapshot the clipboard and re-check its change count, the job and focus.
/// 8. Offer the paste, post Cmd+V, then restore after a read if the clipboard is still ours.
public struct GuardedPaster: Sendable {
    public typealias Sleeper = @Sendable (Duration) async -> Void

    /// Roles that can never accept a paste.
    public static let nonEditableRoles: Set<String> = [
        "AXButton", "AXMenuItem", "AXMenuBarItem", "AXMenuButton", "AXCheckBox", "AXRadioButton",
        "AXSlider", "AXPopUpButton", "AXDisclosureTriangle", "AXIncrementor", "AXSecureTextField",
    ]
    public static let secureTextField = "AXSecureTextField"

    public let pasteboard: any PasteboardAccess
    public let focus: any FocusInspector
    public let poster: any KeystrokePoster
    public var settings: AppSettings
    public let sleep: Sleeper

    public init(
        pasteboard: any PasteboardAccess,
        focus: any FocusInspector,
        poster: any KeystrokePoster,
        settings: AppSettings,
        sleep: @escaping Sleeper = { try? await Task.sleep(for: $0) }
    ) {
        self.pasteboard = pasteboard
        self.focus = focus
        self.poster = poster
        self.settings = settings
        self.sleep = sleep
    }

    @MainActor
    public func deliver(_ text: String, to target: DeliveryTarget,
                        isCurrent: @escaping @Sendable () async -> Bool,
                        onPastePosted: @escaping @Sendable () async -> Void = {}) async -> DeliveryOutcome {
        await deliver(text, to: target, after: nil, isCurrent: isCurrent, onPastePosted: onPastePosted).outcome
    }

    @MainActor
    func deliver(
        _ text: String, to target: DeliveryTarget, after previous: PasteContinuation?,
        isCurrent: @escaping @Sendable () async -> Bool,
        onPastePosted: @escaping @Sendable () async -> Void = {},
        onInserted: @MainActor @Sendable (String) -> Void = { _ in }
    ) async -> (outcome: DeliveryOutcome, continuation: PasteContinuation?) {
        guard await isCurrent() else { return (.cancelled, nil) }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return (.held(.emptyText), nil) }
        if let reason = gate(target) { return (.held(reason), nil) }

        let clipboardMark = pasteboard.changeCount
        let snapshot = pasteboard.snapshot(limitBytes: PasteboardMarkers.snapshotLimitBytes)
        guard await isCurrent() else { return (.cancelled, nil) }
        if let reason = gate(target) { return (.held(reason), nil) }
        let revision = focus.continuationRevision()
        let inserted: String
        if let previous, previous.target == target, previous.revision == revision {
            inserted = PasteContinuation.join(previous: previous.text, next: text)
        } else {
            inserted = text
        }

        // Hex src/paste/clipboard_restore.rs and src/paste/macos/promise.rs.
        guard pasteboard.changeCount == clipboardMark else { return (.held(.clipboardContended), nil) }
        let receipt = settings.restoreClipboard && snapshot.canRestore
            ? pasteboard.offerPromisedTransient(inserted) : nil
        let ours = receipt != nil ? pasteboard.changeCount : pasteboard.writeTransient(inserted)
        guard poster.postPaste() else {
            restoreIfOwned(snapshot, ours: ours)
            return (.held(.noAccessibility), nil)
        }

        onInserted(inserted)
        await onPastePosted()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        await sleep(.milliseconds(max(0, settings.pasteSettleMilliseconds)))
        if let receipt {
            while !receipt.wasRead, pasteboard.changeCount == ours, pasteboard.canServePromise(),
                  ContinuousClock.now < deadline, !Task.isCancelled {
                // Yield the main run loop so the pasteboard server can call the provider.
                try? await Task.sleep(for: .milliseconds(50))
            }
            if pasteboard.changeCount == ours {
                if receipt.wasRead {
                    restoreIfOwned(snapshot, ours: ours)
                } else {
                    // Leave concrete text for a reader that missed the promise window.
                    _ = pasteboard.writeTransient(inserted)
                }
            }
        }
        LVLog.delivery.info("pasted")
        let continuation = if receipt?.wasRead == false {
            nil as PasteContinuation?
        } else {
            revision.map { PasteContinuation(target: target, revision: $0, text: inserted) }
        }
        return (.pasted, continuation)
    }

    /// Returns the first failing pre-write gate, or nil when paste may proceed.
    @MainActor
    func gate(_ target: DeliveryTarget) -> DeliveryHoldReason? {
        guard let front = focus.frontmost() else {
            return focus.isRunning(pid: target.pid) ? .focusChanged : .targetGone
        }
        if front.pid != target.pid {
            return focus.isRunning(pid: target.pid) ? .focusChanged : .targetGone
        }
        if let expected = target.launchDate, let actual = front.launchDate, expected != actual {
            return .targetGone // pid reused by a different process
        }

        // Cheap local check before the (up to 250 ms) AX round-trip.
        if focus.isSecureInputEnabled() { return .secureInput }
        let element = focus.focusedElement(pid: target.pid)
        if case .element(let info) = element,
           info.role == Self.secureTextField || info.subrole == Self.secureTextField {
            return .secureInput
        }

        if case .element(let info) = element {
            if info.isEnabled == false { return .notEditable }
            if let role = info.role, Self.nonEditableRoles.contains(role) { return .notEditable }
        }

        if !focus.isAccessibilityTrusted() { return .noAccessibility }
        return nil
    }

    /// Restores the snapshot only if the clipboard still holds our transient write.
    @MainActor
    private func restoreIfOwned(_ snapshot: PasteboardSnapshot, ours: Int) {
        guard pasteboard.changeCount == ours else {
            LVLog.delivery.info("clipboard changed during delivery; not restoring")
            return
        }
        guard snapshot.canRestore else { return }
        _ = pasteboard.restore(snapshot)
    }
}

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
/// 7. snapshot clipboard (25 MB cap) -> transient write (record change count)
/// 8. re-check job fence, focus and secure input right before the keystroke
///    (on failure restore the clipboard if still ours)
/// 9. post Cmd+V -> settle -> restore only if the change count is still ours, the snapshot is
///    restorable and the user wants restores.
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
        // 1. Job fence.
        guard await isCurrent() else { return .cancelled }
        // 2. Nothing to paste.
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .held(.emptyText) }
        // 3-6. Pre-write gates; none of them touch the clipboard.
        if let reason = gate(target) { return .held(reason) }

        // 7. Snapshot + transient write.
        let snapshot = pasteboard.snapshot(limitBytes: PasteboardMarkers.snapshotLimitBytes)
        let ours = pasteboard.writeTransient(text)

        // 8. Re-check immediately before the keystroke (the fence call may suspend).
        guard await isCurrent() else {
            restoreIfOwned(snapshot, ours: ours)
            return .cancelled
        }
        if let reason = gate(target) {
            restoreIfOwned(snapshot, ours: ours)
            return .held(reason)
        }

        // 9. Paste, settle, conditional restore.
        guard poster.postPaste() else {
            restoreIfOwned(snapshot, ours: ours)
            return .held(.noAccessibility)
        }
        await onPastePosted()
        await self.sleep(.milliseconds(max(0, settings.pasteSettleMilliseconds)))
        if settings.restoreClipboard {
            restoreIfOwned(snapshot, ours: ours)
        }
        LVLog.delivery.info("pasted")
        return .pasted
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

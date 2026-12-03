import LVCore
import os

/// Coordinates mutual exclusion and fallback between the default copy-mode Carbon shortcut and the
/// opt-in Accessibility Enhanced Mode event tap:
///
/// - Copy mode (`!settings.accessibilityEnhancedMode`): never queries Accessibility, keeps the
///   Enhanced Mode event tap stopped, and registers `settings.copyShortcut` when enabled.
/// - Enhanced Mode opted in AND Accessibility granted AND event tap running: unregisters the
///   copy-mode Carbon shortcut *before* starting the event tap so both are never active together.
/// - Enhanced Mode opted in BUT Accessibility unavailable/revoked (or event tap creation failed):
///   stops the event tap and falls back to the copy-mode Carbon shortcut (when enabled) so the
///   user keeps a working no-admin shortcut alongside the menu bar fallback.
@MainActor
public final class InputModeController {
    private let copyHotkeys: any CopyShortcutMonitoring
    private let enhancedHotkeys: any HotkeyMonitoring
    private let onEnhancedStarted: (AsyncStream<DictationIntent>) -> Void
    private let onEnhancedStopped: () -> Void

    public private(set) var enhancedActive = false
    public private(set) var copyStatus: CopyShortcutStatus = .disabled

    public init(
        copyHotkeys: any CopyShortcutMonitoring,
        enhancedHotkeys: any HotkeyMonitoring,
        onEnhancedStarted: @escaping (AsyncStream<DictationIntent>) -> Void = { _ in },
        onEnhancedStopped: @escaping () -> Void = {}
    ) {
        self.copyHotkeys = copyHotkeys
        self.enhancedHotkeys = enhancedHotkeys
        self.onEnhancedStarted = onEnhancedStarted
        self.onEnhancedStopped = onEnhancedStopped
    }

    /// Reconciles active registrations with the current settings and permission state.
    /// `isAccessibilityGranted` is an `@autoclosure` so copy mode never evaluates it.
    public func reconcile(
        settings: AppSettings,
        isAccessibilityGranted: @autoclosure () -> Bool,
        isRecordingShortcut: Bool = false,
        forceRetryCopyShortcut: Bool = false
    ) {
        if settings.accessibilityEnhancedMode {
            if isAccessibilityGranted() {
                // Release the copy-mode Carbon registration before arming Enhanced Mode so the two
                // paths never coexist or produce duplicate/ambiguous actions.
                copyHotkeys.unregister()
                if !enhancedActive {
                    do {
                        let stream = try enhancedHotkeys.start(settings.hotkey)
                        enhancedActive = true
                        onEnhancedStarted(stream)
                    } catch {
                        enhancedActive = false
                        LVLog.input.error("hotkey monitor did not start")
                    }
                } else {
                    enhancedHotkeys.update(settings.hotkey)
                }
                if enhancedActive {
                    copyStatus = settings.copyShortcut.isEnabled ? .pausedForEnhancedMode : .disabled
                    return
                }
            } else {
                stopEnhanced()
            }
        } else {
            stopEnhanced()
        }

        // Copy mode (or fallback when Enhanced Mode is opted into without Accessibility trust).
        guard settings.copyShortcut.isEnabled else {
            copyHotkeys.unregister()
            copyStatus = .disabled
            return
        }

        if isRecordingShortcut {
            copyHotkeys.unregister()
            copyStatus = .recording
            return
        }

        if !forceRetryCopyShortcut,
           copyHotkeys.registeredShortcut == settings.copyShortcut,
           copyStatus == .enabled(settings.copyShortcut) {
            return
        }

        switch copyHotkeys.register(settings.copyShortcut) {
        case .registered:
            copyStatus = .enabled(settings.copyShortcut)
        case .conflict(let reason):
            copyStatus = .conflict(settings.copyShortcut, reason)
        case .unavailable(let reason):
            copyStatus = .unavailable(settings.copyShortcut, reason)
        }
    }

    public func stopEnhanced() {
        guard enhancedActive else { return }
        enhancedHotkeys.stop()
        enhancedActive = false
        onEnhancedStopped()
    }

    public func shutdown() {
        stopEnhanced()
        copyHotkeys.shutdown()
        copyStatus = .disabled
    }
}

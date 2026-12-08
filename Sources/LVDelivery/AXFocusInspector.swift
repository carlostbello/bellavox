import AppKit
import ApplicationServices
import Carbon.HIToolbox
import LVCore

/// Real `FocusInspector`: NSWorkspace for the frontmost app, HIToolbox for secure input, and
/// the AX API for the focused element's role/subrole/enabled state. Never reads values/titles.
@MainActor
public final class AXFocusInspector: FocusInspector {
    /// Upper bound on any single AX round trip so a hung target app cannot stall delivery.
    public static let messagingTimeoutSeconds: Float = 0.25

    private var inputActivity: PasteInputActivity?

    public nonisolated init() {}

    public func continuationRevision() -> UInt64? {
        if inputActivity == nil, isAccessibilityTrusted() { inputActivity = PasteInputActivity() }
        return inputActivity?.currentRevision
    }

    public func frontmost() -> FrontmostProcess? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return FrontmostProcess(pid: app.processIdentifier, bundleID: app.bundleIdentifier, launchDate: app.launchDate)
    }

    public func isRunning(pid: Int32) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return !app.isTerminated
    }

    public func isSecureInputEnabled() -> Bool {
        IsSecureEventInputEnabled()
    }

    public func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    public func focusedElement(pid: Int32) -> FocusedElementQuery {
        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(app, Self.messagingTimeoutSeconds)
        var focused: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused)
        switch error {
        case .success:
            break
        case .noValue, .attributeUnsupported:
            return .noValue
        default:
            return .unavailable
        }
        guard let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return .noValue }
        let element = unsafeDowncast(focused, to: AXUIElement.self) // type id checked above
        _ = AXUIElementSetMessagingTimeout(element, Self.messagingTimeoutSeconds)
        return .element(FocusedElementInfo(
            role: Self.string(element, kAXRoleAttribute),
            subrole: Self.string(element, kAXSubroleAttribute),
            isEnabled: Self.bool(element, kAXEnabledAttribute)
        ))
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == CFStringGetTypeID()
        else { return nil }
        return unsafeDowncast(value, to: CFString.self) as String
    }

    private static func bool(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == CFBooleanGetTypeID()
        else { return nil }
        return CFBooleanGetValue(unsafeDowncast(value, to: CFBoolean.self))
    }
}

import Carbon.HIToolbox
import CoreGraphics
import Foundation
import LVCore

/// Posts layout-correct Cmd+V from a private event source. This type can post nothing else:
/// there is no code path that synthesizes Return/Enter.
@MainActor
public final class CGKeystrokePoster: KeystrokePoster {
    public nonisolated init() {}

    public func postPaste() -> Bool {
        // `.privateState` so held physical modifiers (e.g. the Right Option trigger) do not leak in.
        guard let source = CGEventSource(stateID: .privateState) else { return false }
        let key = CGKeyCode(Self.virtualKeyForV())
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false)
        else { return false }
        for event in [down, up] {
            event.flags = .maskCommand
            event.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.value)
        }
        down.post(tap: .cgAnnotatedSessionEventTap)
        up.post(tap: .cgAnnotatedSessionEventTap)
        return true
    }

    /// The virtual key code that produces "v" with Command held in the current keyboard layout
    /// (so Dvorak / Colemak / "Dvorak - QWERTY ⌘" paste correctly). Falls back to `kVK_ANSI_V`.
    /// TIS calls must run on the main thread, hence `@MainActor`.
    /// String value of `kTISPropertyUnicodeKeyLayoutData`. Spelled as a literal because the Carbon
    /// global is a non-Sendable `CFStringRef` that Swift 6 rejects (same pattern as
    /// `AXTrustedCheckOptionPrompt` in LVCapture/SystemPermissions.swift). Confirm on the runner.
    static let unicodeKeyLayoutDataKey: CFString = "TISPropertyUnicodeKeyLayoutData" as CFString

    static func virtualKeyForV() -> UInt16 {
        let fallback = UInt16(kVK_ANSI_V)
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let rawLayout = TISGetInputSourceProperty(source, Self.unicodeKeyLayoutDataKey)
        else { return fallback }
        let layoutData = Unmanaged<CFData>.fromOpaque(rawLayout).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(layoutData) else { return fallback }
        let target = UniChar(UInt8(ascii: "v"))
        let commandState = UInt32((cmdKey >> 8) & 0xFF)
        let keyboardType = UInt32(LMGetKbdType())
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        var chars = [UniChar](repeating: 0, count: 4)
        for code in UInt16(0)..<UInt16(128) {
            var deadKeyState: UInt32 = 0
            var length: UniCharCount = 0
            let status = UCKeyTranslate(
                layout, code, UInt16(kUCKeyActionDown), commandState, keyboardType,
                OptionBits(1 << kUCKeyTranslateNoDeadKeysBit), &deadKeyState,
                UniCharCount(chars.count), &length, &chars
            )
            if status == noErr, length == 1, chars[0] == target { return code }
        }
        return fallback
    }
}

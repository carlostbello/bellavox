import ApplicationServices
import Foundation

/// Focused-window and field reads for the two dictation vocabulary features.
public enum AXDictationText {
    private static let timeout: Float = 0.25

    public struct WindowText: Sendable {
        public let text: String
        public let documentAttributes: [String]
    }

    public static func window(pid: pid_t) -> WindowText? {
        guard let app = application(pid) else { return nil }
        let focused = element(app, kAXFocusedUIElementAttribute)
        let window = element(app, kAXFocusedWindowAttribute)
        let main = element(app, kAXMainWindowAttribute)
        var documents: [String] = []
        for node in [focused, window, main].compactMap({ $0 }) {
            guard !secure(node) else { continue }
            for key in ["AXFilename", kAXDocumentAttribute] {
                guard !Task.isCancelled else { return nil }
                if let raw = attribute(node, key) {
                    if let url = raw as? URL { documents.append(url.absoluteString) }
                    else if let string = raw as? String { documents.append(string) }
                }
            }
        }

        let maxNodes = 1_500
        let maxBytes = 32 * 1_024
        let maxUnits = 4 * 1_024
        var queue: [(AXUIElement, Int)] = []
        if let focused { queue.append((focused, 0)) }
        if let root = window ?? main, focused.map({ !CFEqual($0, root) }) ?? true { queue.append((root, 0)) }
        let deadline = ContinuousClock.now + .milliseconds(150)
        var cursor = 0
        var bytes: [UInt8] = []
        while cursor < queue.count, bytes.count < maxBytes, ContinuousClock.now < deadline, !Task.isCancelled {
            let (node, depth) = queue[cursor]
            cursor += 1
            guard !secure(node) else { continue }
            for part in [value(node, maxUnits: maxUnits, visibleRange: true),
                         string(node, kAXTitleAttribute, maxUnits: maxUnits),
                         string(node, kAXDescriptionAttribute, maxUnits: maxUnits)].compactMap({ $0 }) {
                let room = maxBytes - bytes.count - 1
                if room <= 0 { break }
                let utf8 = part.utf8
                let count = min(room, utf8.count)
                var end = utf8.index(utf8.startIndex, offsetBy: count)
                while end < utf8.endIndex, utf8[end] & 0xc0 == 0x80 { end = utf8.index(before: end) }
                bytes += utf8[..<end]
                bytes.append(10)
            }
            guard depth < 40, queue.count < maxNodes, bytes.count < maxBytes else { continue }
            var children: CFArray?
            guard AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0, maxNodes - queue.count, &children) == .success,
                  let children = children as? [AXUIElement] else { continue }
            for child in children where focused.map({ !CFEqual($0, child) }) ?? true {
                if bound(child) { queue.append((child, depth + 1)) }
            }
        }
        return WindowText(text: String(decoding: bytes, as: UTF8.self), documentAttributes: documents)
    }

    /// AX references are immutable, and the watch sends each snapshot to one read at a time.
    struct PasteFocus: @unchecked Sendable {
        let app: AXUIElement
        let window: AXUIElement
        let field: AXUIElement

        static func capture(pid: pid_t) -> Self? {
            guard let app = application(pid),
                  let window = element(app, kAXFocusedWindowAttribute),
                  let field = element(app, kAXFocusedUIElementAttribute), !secure(field) else { return nil }
            return Self(app: app, window: window, field: field)
        }

        /// The identity is checked before each field value read.
        func read() -> (focused: Bool, text: String?) {
            guard AXIsProcessTrusted(),
                  let currentWindow = element(app, kAXFocusedWindowAttribute), CFEqual(window, currentWindow),
                  let currentField = element(app, kAXFocusedUIElementAttribute), CFEqual(field, currentField) else {
                return (false, nil)
            }
            return (true, secure(field) ? nil : value(field, maxUnits: 20_000, visibleRange: false))
        }
    }

    private static func application(_ pid: pid_t) -> AXUIElement? {
        guard pid != ProcessInfo.processInfo.processIdentifier, AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        return bound(app) ? app : nil
    }

    private static func bound(_ target: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(target, timeout) == .success
    }

    private static func attribute(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success else { return nil }
        return value
    }

    private static func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = attribute(node, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = unsafeDowncast(value, to: AXUIElement.self)
        return bound(element) ? element : nil
    }

    private static func secure(_ node: AXUIElement) -> Bool {
        string(node, kAXRoleAttribute) == GuardedPaster.secureTextField
            || string(node, kAXSubroleAttribute) == GuardedPaster.secureTextField
    }

    private static func string(_ node: AXUIElement, _ key: String, maxUnits: Int = 256) -> String? {
        guard let raw = attribute(node, key), CFGetTypeID(raw) == CFStringGetTypeID() else { return nil }
        let string = unsafeDowncast(raw, to: CFString.self)
        guard CFStringGetLength(string) <= maxUnits else { return nil }
        return string as String
    }

    private static func value(_ node: AXUIElement, maxUnits: Int, visibleRange: Bool) -> String? {
        if let count = attribute(node, kAXNumberOfCharactersAttribute) as? NSNumber, count.int64Value > maxUnits {
            guard visibleRange, let raw = attribute(node, kAXVisibleCharacterRangeAttribute),
                  CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
            var range = CFRange()
            guard AXValueGetValue(unsafeDowncast(raw, to: AXValue.self), .cfRange, &range),
                  range.location >= 0, range.length > 0 else { return nil }
            range.length = min(range.length, maxUnits)
            guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
            var value: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(node, kAXStringForRangeParameterizedAttribute as CFString,
                                                              parameter, &value) == .success,
                  let value, CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
            let string = unsafeDowncast(value, to: CFString.self)
            guard CFStringGetLength(string) <= maxUnits else { return nil }
            return string as String
        }
        return string(node, kAXValueAttribute, maxUnits: maxUnits)
    }
}

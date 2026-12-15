import Carbon.HIToolbox
import Foundation
import LVCore
import os

/// Narrow seam over Carbon's global hotkey C API so `CarbonCopyShortcutMonitor` can be exercised
/// deterministically in unit tests as well as against the live HIToolbox dispatcher.
@MainActor
public protocol CarbonHotKeyBackend: AnyObject {
    typealias EventCallback = (CopyShortcutEvent.Kind, UInt32, UInt32) -> CopyShortcutEventDisposition

    func installHandler(_ callback: @escaping EventCallback) -> OSStatus
    func removeHandler()
    func hasEnabledSymbolicHotKey(keyCode: UInt16, carbonModifiers: UInt32) -> Bool
    func registerHotKey(keyCode: UInt32, carbonModifiers: UInt32, signature: UInt32, id: UInt32) -> (status: OSStatus, token: UInt64?)
    @discardableResult
    func unregisterHotKey(token: UInt64) -> OSStatus
}

extension CopyShortcutModifiers {
    /// Carbon `RegisterEventHotKey` modifier flags (`Events.h`: `controlKey`, `optionKey`, `shiftKey`, `cmdKey`).
    public var carbonFlags: UInt32 {
        var flags: UInt32 = 0
        if contains(.control) { flags |= UInt32(controlKey) }
        if contains(.option) { flags |= UInt32(optionKey) }
        if contains(.shift) { flags |= UInt32(shiftKey) }
        if contains(.command) { flags |= UInt32(cmdKey) }
        return flags
    }
}

/// Production HIToolbox implementation. Confined to the main thread (`RegisterEventHotKey`,
/// `InstallEventHandler`, and `CopySymbolicHotKeys` are main-thread APIs). Never touches
/// Accessibility, Input Monitoring, event taps, or `PushSymbolicHotKeyMode`.
@MainActor
public final class SystemCarbonHotKeyBackend: CarbonHotKeyBackend {
    private static let symbolicKeyCodeKey = "kHISymbolicHotKeyCode"
    private static let symbolicModifiersKey = "kHISymbolicHotKeyModifiers"
    private static let symbolicEnabledKey = "kHISymbolicHotKeyEnabled"
    private static let standardModifierMask = Int(cmdKey | optionKey | controlKey | shiftKey)

    private final class NativeState: @unchecked Sendable {
        var handlerRef: EventHandlerRef?
        var hotKeys: [UInt64: EventHotKeyRef] = [:]
        var nextToken: UInt64 = 1

        func cleanupAll() {
            let refs = Array(hotKeys.values)
            hotKeys.removeAll()
            for ref in refs {
                _ = UnregisterEventHotKey(ref)
            }
            if let handlerRef {
                self.handlerRef = nil
                _ = RemoveEventHandler(handlerRef)
            }
        }
    }

    private let native = NativeState()
    private var callback: EventCallback?

    public init() {}

    deinit {
        native.cleanupAll()
    }

    public func installHandler(_ callback: @escaping EventCallback) -> OSStatus {
        self.callback = callback
        if native.handlerRef != nil { return noErr }

        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        var ref: EventHandlerRef?
        let status = InstallEventHandler(
            GetEventDispatcherTarget(),
            bellaVoxCarbonHotKeyHandler,
            specs.count,
            &specs,
            Unmanaged.passUnretained(self).toOpaque(),
            &ref
        )
        if status == noErr {
            native.handlerRef = ref
        }
        return status
    }

    public func removeHandler() {
        callback = nil
        if let handlerRef = native.handlerRef {
            native.handlerRef = nil
            _ = RemoveEventHandler(handlerRef)
        }
    }

    public func hasEnabledSymbolicHotKey(keyCode: UInt16, carbonModifiers: UInt32) -> Bool {
        var rawArray: Unmanaged<CFArray>?
        let status = CopySymbolicHotKeys(&rawArray)
        guard status == noErr, let entries = rawArray?.takeRetainedValue() as? [[String: Any]] else {
            return false
        }
        let targetCode = Int(keyCode)
        let targetModifiers = Int(carbonModifiers) & Self.standardModifierMask
        for entry in entries {
            guard (entry[Self.symbolicEnabledKey] as? Bool) == true,
                  let entryCode = entry[Self.symbolicKeyCodeKey] as? Int,
                  let entryModifiers = entry[Self.symbolicModifiersKey] as? Int else {
                continue
            }
            // Arrow and function keys in `CopySymbolicHotKeys` carry `kEventKeyModifierFnMask`
            // alongside the user modifier bits; masking to `cmd|opt|ctrl|shift` detects conflicts
            // such as ⌃← / ⌃F2 without touching unrelated chords.
            if entryCode == targetCode && (entryModifiers & Self.standardModifierMask) == targetModifiers {
                return true
            }
        }
        return false
    }

    public func registerHotKey(keyCode: UInt32, carbonModifiers: UInt32, signature: UInt32, id: UInt32) -> (status: OSStatus, token: UInt64?) {
        var hotKeyRef: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: signature, id: id)
        let status = RegisterEventHotKey(
            keyCode,
            carbonModifiers,
            hotKeyID,
            GetEventDispatcherTarget(),
            OptionBits(kEventHotKeyExclusive),
            &hotKeyRef
        )
        guard status == noErr, let hotKeyRef else {
            if let hotKeyRef { _ = UnregisterEventHotKey(hotKeyRef) }
            return (status, nil)
        }
        let token = native.nextToken
        native.nextToken &+= 1
        native.hotKeys[token] = hotKeyRef
        return (noErr, token)
    }

    @discardableResult
    public func unregisterHotKey(token: UInt64) -> OSStatus {
        guard let ref = native.hotKeys.removeValue(forKey: token) else {
            return OSStatus(eventHotKeyInvalidErr)
        }
        return UnregisterEventHotKey(ref)
    }

    fileprivate func dispatch(kind: CopyShortcutEvent.Kind, signature: UInt32, id: UInt32) -> OSStatus {
        guard let callback else { return OSStatus(eventNotHandledErr) }
        switch callback(kind, signature, id) {
        case .notOurs:
            return OSStatus(eventNotHandledErr)
        case .ignored, .toggle:
            return noErr
        }
    }
}

private func bellaVoxCarbonHotKeyHandler(
    nextHandler: EventHandlerCallRef?,
    event: EventRef?,
    userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
    guard GetEventClass(event) == UInt32(kEventClassKeyboard) else {
        return OSStatus(eventNotHandledErr)
    }
    let kind: CopyShortcutEvent.Kind
    switch Int(GetEventKind(event)) {
    case kEventHotKeyPressed:
        kind = .pressed
    case kEventHotKeyReleased:
        kind = .released
    default:
        return OSStatus(eventNotHandledErr)
    }

    var hotKeyID = EventHotKeyID()
    var actualSize = 0
    let paramStatus = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        &actualSize,
        &hotKeyID
    )
    guard paramStatus == noErr, actualSize == MemoryLayout<EventHotKeyID>.size else {
        return OSStatus(eventNotHandledErr)
    }

    let backend = Unmanaged<SystemCarbonHotKeyBackend>.fromOpaque(userData).takeUnretainedValue()
    let signature = hotKeyID.signature
    let id = hotKeyID.id
    return MainActor.assumeIsolated {
        backend.dispatch(kind: kind, signature: signature, id: id)
    }
}

/// Manages one Carbon global shortcut without Accessibility.
///
/// Rebinding or disabling always unregisters the previous binding first, bumps the monotonic
/// registration ID so any queued event from an older binding is ignored, checks system symbolic
/// hotkeys without modifying them, and registers exclusively so cross-process collisions surface as
/// `.conflict(.alreadyInUse)` instead of double-firing.
@MainActor
public final class CarbonCopyShortcutMonitor: CopyShortcutMonitoring {
    private let backend: any CarbonHotKeyBackend
    private let clock: any HostClock
    private var machine: CopyShortcutStateMachine
    private var handlerInstalled = false
    private var activeToken: UInt64?
    private var nextRegistrationID: UInt32 = 0
    private var triggerHandler: (@MainActor @Sendable () -> Void)?

    public private(set) var registeredShortcut: CopyShortcutConfiguration?
    public var activeRegistrationID: UInt32? { machine.activeRegistrationID }

    public init(
        backend: (any CarbonHotKeyBackend)? = nil,
        clock: any HostClock = SystemHostClock(),
        stateMachine: CopyShortcutStateMachine = CopyShortcutStateMachine()
    ) {
        self.backend = backend ?? SystemCarbonHotKeyBackend()
        self.clock = clock
        self.machine = stateMachine
    }

    public func setTriggerHandler(_ handler: (@MainActor @Sendable () -> Void)?) {
        self.triggerHandler = handler
    }

    public func register(_ shortcut: CopyShortcutConfiguration) -> CopyShortcutRegistrationResult {
        // Always release any existing binding first so rebinding or a failed update never leaves a
        // stale hotkey registered.
        unregister()

        if let issue = shortcut.validationIssue {
            LVLog.input.notice("copy shortcut rejected reason=\(issue.rawValue, privacy: .public)")
            return .unavailable(.invalidShortcut(issue))
        }

        if !handlerInstalled {
            let handlerStatus = backend.installHandler { [weak self] kind, signature, id in
                guard let self else { return .notOurs }
                return self.handleCarbonEvent(kind: kind, signature: signature, registrationID: id)
            }
            guard handlerStatus == noErr else {
                LVLog.input.error("copy shortcut handler install failed status=\(handlerStatus, privacy: .public)")
                return .unavailable(.registrationFailed(status: handlerStatus))
            }
            handlerInstalled = true
        }

        let carbonModifiers = shortcut.modifiers.carbonFlags
        if backend.hasEnabledSymbolicHotKey(keyCode: shortcut.keyCode, carbonModifiers: carbonModifiers) {
            LVLog.input.notice("copy shortcut conflicts with enabled symbolic hotkey")
            return .conflict(.systemShortcut)
        }

        nextRegistrationID = nextRegistrationID == .max ? 1 : nextRegistrationID + 1
        let registrationID = nextRegistrationID
        let outcome = backend.registerHotKey(
            keyCode: UInt32(shortcut.keyCode),
            carbonModifiers: carbonModifiers,
            signature: machine.eventSignature,
            id: registrationID
        )

        if outcome.status == OSStatus(eventHotKeyExistsErr) {
            if let token = outcome.token { _ = backend.unregisterHotKey(token: token) }
            LVLog.input.notice("copy shortcut already registered elsewhere")
            return .conflict(.alreadyInUse)
        }

        guard outcome.status == noErr, let token = outcome.token else {
            if let token = outcome.token { _ = backend.unregisterHotKey(token: token) }
            let reportedStatus = outcome.status == noErr ? -1 : outcome.status
            LVLog.input.error("copy shortcut registration failed status=\(reportedStatus, privacy: .public)")
            return .unavailable(.registrationFailed(status: reportedStatus))
        }

        activeToken = token
        registeredShortcut = shortcut
        machine.activate(registrationID: registrationID)
        LVLog.input.info("copy shortcut registered id=\(registrationID, privacy: .public)")
        return .registered
    }

    public func unregister() {
        let hadBinding = activeToken != nil
        machine.deactivate()
        registeredShortcut = nil
        if let token = activeToken {
            activeToken = nil
            _ = backend.unregisterHotKey(token: token)
        }
        if hadBinding {
            LVLog.input.info("copy shortcut unregistered")
        }
    }

    public func shutdown() {
        unregister()
        if handlerInstalled {
            handlerInstalled = false
            backend.removeHandler()
        }
    }

    @discardableResult
    func handleCarbonEvent(kind: CopyShortcutEvent.Kind, signature: UInt32, registrationID: UInt32) -> CopyShortcutEventDisposition {
        let event = CopyShortcutEvent(kind: kind, signature: signature, registrationID: registrationID, time: clock.now())
        let disposition = machine.handle(event)
        if disposition == .toggle {
            triggerHandler?()
        }
        return disposition
    }
}

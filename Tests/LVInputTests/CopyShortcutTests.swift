import Carbon.HIToolbox
import Foundation
import LVCore
import LVTestSupport
import Testing
@testable import LVInput

// MARK: - Test doubles

@MainActor
private final class FakeCarbonBackend: CarbonHotKeyBackend {
    struct Registration: Equatable {
        let token: UInt64
        let keyCode: UInt32
        let carbonModifiers: UInt32
        let signature: UInt32
        let id: UInt32
    }

    var installStatus: OSStatus = noErr
    var nextRegisterStatus: OSStatus = noErr
    var returnNilTokenOnSuccess = false
    var symbolicConflicts: Set<String> = []
    private(set) var handlerInstalled = false
    private(set) var installCount = 0
    private(set) var removeCount = 0
    private(set) var activeRegistrations: [UInt64: Registration] = [:]
    private(set) var history: [String] = []
    private var nextToken: UInt64 = 100
    private var callback: EventCallback?
    var externalLogger: ((String) -> Void)?

    private func log(_ entry: String) {
        history.append(entry)
        externalLogger?(entry)
    }

    func key(code: UInt16, modifiers: UInt32) -> String { "\(code):\(modifiers)" }

    func installHandler(_ callback: @escaping EventCallback) -> OSStatus {
        installCount += 1
        log("installHandler")
        guard installStatus == noErr else { return installStatus }
        self.callback = callback
        handlerInstalled = true
        return noErr
    }

    func removeHandler() {
        removeCount += 1
        handlerInstalled = false
        callback = nil
        log("removeHandler")
    }

    func hasEnabledSymbolicHotKey(keyCode: UInt16, carbonModifiers: UInt32) -> Bool {
        symbolicConflicts.contains(key(code: keyCode, modifiers: carbonModifiers))
    }

    func registerHotKey(keyCode: UInt32, carbonModifiers: UInt32, signature: UInt32, id: UInt32) -> (status: OSStatus, token: UInt64?) {
        log("register:\(keyCode):\(carbonModifiers):id=\(id)")
        guard nextRegisterStatus == noErr else {
            return (nextRegisterStatus, nil)
        }
        if returnNilTokenOnSuccess {
            return (noErr, nil)
        }
        let token = nextToken
        nextToken += 1
        activeRegistrations[token] = Registration(
            token: token,
            keyCode: keyCode,
            carbonModifiers: carbonModifiers,
            signature: signature,
            id: id
        )
        return (noErr, token)
    }

    @discardableResult
    func unregisterHotKey(token: UInt64) -> OSStatus {
        log("unregister:\(token)")
        guard activeRegistrations.removeValue(forKey: token) != nil else {
            return OSStatus(eventHotKeyInvalidErr)
        }
        return noErr
    }

    func emit(_ kind: CopyShortcutEvent.Kind, signature: UInt32 = CopyShortcutStateMachine.signature, id: UInt32) -> CopyShortcutEventDisposition {
        callback?(kind, signature, id) ?? .notOurs
    }
}

private final class SpyEnhancedHotkeyMonitor: HotkeyMonitoring, @unchecked Sendable {
    var shouldThrow: HotkeyMonitorError?
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var updatedConfigs: [HotkeyConfiguration] = []
    var externalLogger: (@MainActor (String) -> Void)?

    func start(_ configuration: HotkeyConfiguration) throws -> AsyncStream<DictationIntent> {
        startCount += 1
        let logger = externalLogger
        MainActor.assumeIsolated { logger?("enhanced.start") }
        if let shouldThrow { throw shouldThrow }
        return AsyncStream { _ in }
    }

    func update(_ configuration: HotkeyConfiguration) {
        updatedConfigs.append(configuration)
    }

    func sessionEnded() {}
    func finalizingEnded() {}

    func stop() {
        stopCount += 1
        let logger = externalLogger
        MainActor.assumeIsolated { logger?("enhanced.stop") }
    }
}

// MARK: - Pure state machine tests

@Suite("CopyShortcutStateMachine")
struct CopyShortcutStateMachineTests {
    let t0 = HostTime(nanos: 1_000_000_000)
    func at(_ s: Double) -> HostTime { t0.adding(seconds: s) }

    func event(_ kind: CopyShortcutEvent.Kind, _ s: Double, sig: UInt32 = CopyShortcutStateMachine.signature, id: UInt32 = 1) -> CopyShortcutEvent {
        CopyShortcutEvent(kind: kind, signature: sig, registrationID: id, time: at(s))
    }

    @Test func pressTogglesOnceAndReleaseNeverStops() {
        var m = CopyShortcutStateMachine()
        m.activate(registrationID: 1)

        #expect(m.handle(event(.pressed, 0.0)) == .toggle)
        #expect(m.isChordHeld)
        // Holding the chord for several seconds and releasing does NOT stop dictation.
        #expect(m.handle(event(.released, 1.8)) == .ignored)
        #expect(!m.isChordHeld)

        // Second press stops dictation.
        #expect(m.handle(event(.pressed, 4.0)) == .toggle)
        #expect(m.handle(event(.released, 4.1)) == .ignored)
    }

    @Test func repeatedPressesWhileHeldAreSuppressedIndefinitely() {
        var m = CopyShortcutStateMachine()
        m.activate(registrationID: 1)

        #expect(m.handle(event(.pressed, 0.0)) == .toggle)
        // Simulate 60 autorepeats over 6 seconds while holding the chord.
        for step in 1...60 {
            let t = Double(step) * 0.1
            #expect(m.handle(event(.pressed, t)) == .ignored)
        }
        #expect(m.handle(event(.released, 6.2)) == .ignored)
        // Next distinct press after release toggles cleanly.
        #expect(m.handle(event(.pressed, 6.6)) == .toggle)
    }

    @Test func rapidBounceWithinMinimumIntervalIsDebounced() {
        var m = CopyShortcutStateMachine()
        m.activate(registrationID: 1)

        #expect(m.handle(event(.pressed, 0.0)) == .toggle)
        #expect(m.handle(event(.released, 0.04)) == .ignored)
        // Switch bounce / accidental double-hit 90 ms after the first press is suppressed.
        #expect(m.handle(event(.pressed, 0.09)) == .ignored)
        #expect(m.handle(event(.released, 0.14)) == .ignored)

        // A deliberate second press >= 250 ms after the first toggle goes through.
        #expect(m.handle(event(.pressed, 0.30)) == .toggle)
    }

    @Test func lostReleaseEventRecoversAfterQuietPeriod() {
        var m = CopyShortcutStateMachine()
        m.activate(registrationID: 1)

        #expect(m.handle(event(.pressed, 0.0)) == .toggle)
        // Suppose a macOS permission alert ate `kEventHotKeyReleased`; 3 s later the user presses again.
        #expect(m.handle(event(.pressed, 3.0)) == .toggle)
    }

    @Test func recognizesOnlyActiveSignatureAndRegistrationID() {
        var m = CopyShortcutStateMachine()
        // Inactive: rejects everything.
        #expect(m.handle(event(.pressed, 0.0, id: 1)) == .notOurs)

        m.activate(registrationID: 1)
        // Foreign signature is not ours.
        #expect(m.handle(event(.pressed, 0.1, sig: 0x5359_5354, id: 1)) == .notOurs)
        // Wrong ID is not ours.
        #expect(m.handle(event(.pressed, 0.2, id: 99)) == .notOurs)

        // Rebind to ID 2: stale ID 1 is now rejected.
        m.activate(registrationID: 2)
        #expect(m.handle(event(.pressed, 0.5, id: 1)) == .notOurs)
        #expect(m.handle(event(.pressed, 0.6, id: 2)) == .toggle)

        m.deactivate()
        #expect(m.handle(event(.pressed, 1.0, id: 2)) == .notOurs)
    }
}

// MARK: - Carbon monitor lifecycle, conflict, rebind and cleanup tests

@Suite("CarbonCopyShortcutMonitor")
@MainActor
struct CarbonCopyShortcutMonitorTests {
    @Test func registersDefaultCtrlOptDAndSuppressesRepeatsAndReleases() {
        let backend = FakeCarbonBackend()
        let clock = ManualClock()
        let monitor = CarbonCopyShortcutMonitor(backend: backend, clock: clock)
        var toggles = 0
        monitor.setTriggerHandler { toggles += 1 }

        let def = CopyShortcutConfiguration()
        #expect(def.displayString == "⌃⌥D")
        #expect(monitor.register(def) == .registered)
        #expect(monitor.registeredShortcut == def)
        #expect(monitor.activeRegistrationID == 1)
        #expect(backend.activeRegistrations.count == 1)
        let reg = backend.activeRegistrations.values.first
        #expect(reg?.keyCode == UInt32(kVK_ANSI_D))
        #expect(reg?.carbonModifiers == UInt32(controlKey | optionKey))
        #expect(reg?.signature == CopyShortcutStateMachine.signature)

        #expect(backend.emit(.pressed, id: 1) == .toggle)
        #expect(toggles == 1)
        clock.advance(seconds: 0.08)
        #expect(backend.emit(.pressed, id: 1) == .ignored)
        clock.advance(seconds: 0.10)
        #expect(backend.emit(.released, id: 1) == .ignored)
        #expect(toggles == 1)

        clock.advance(seconds: 0.50)
        #expect(backend.emit(.pressed, id: 1) == .toggle)
        #expect(toggles == 2)

        monitor.shutdown()
        #expect(backend.activeRegistrations.isEmpty)
        #expect(!backend.handlerInstalled)
        #expect(monitor.registeredShortcut == nil)
        #expect(monitor.activeRegistrationID == nil)
    }

    @Test func rebindingReleasesPreviousShortcutAndRejectsStaleRegistrationID() {
        let backend = FakeCarbonBackend()
        let clock = ManualClock()
        let monitor = CarbonCopyShortcutMonitor(backend: backend, clock: clock)
        var toggles = 0
        monitor.setTriggerHandler { toggles += 1 }

        let first = CopyShortcutConfiguration() // ⌃⌥D
        let second = CopyShortcutConfiguration(isEnabled: true, keyCode: 0x03, modifiers: [.control, .shift]) // ⌃⇧F
        #expect(monitor.register(first) == .registered)
        let firstID = monitor.activeRegistrationID
        #expect(firstID == 1)

        clock.advance(seconds: 1)
        #expect(monitor.register(second) == .registered)
        #expect(monitor.registeredShortcut == second)
        #expect(monitor.activeRegistrationID == 2)
        // Exactly one live registration; the old token was unregistered before registering the new one.
        #expect(backend.activeRegistrations.count == 1)
        #expect(backend.activeRegistrations.values.first?.keyCode == 0x03)
        #expect(backend.history == [
            "installHandler",
            "register:2:6144:id=1",
            "unregister:100",
            "register:3:4608:id=2",
        ])

        // Queued event from old ID 1 is ignored as `.notOurs`; ID 2 triggers.
        #expect(backend.emit(.pressed, id: 1) == .notOurs)
        #expect(toggles == 0)
        #expect(backend.emit(.pressed, id: 2) == .toggle)
        #expect(toggles == 1)
    }

    @Test func conflictAndInvalidRebindStillReleasePreviousShortcut() {
        let backend = FakeCarbonBackend()
        let monitor = CarbonCopyShortcutMonitor(backend: backend, clock: ManualClock())

        #expect(monitor.register(CopyShortcutConfiguration()) == .registered)
        #expect(backend.activeRegistrations.count == 1)

        // 1. Symbolic hotkey conflict (e.g. ⌘⇧4 = keyCode 21, cmdKey | shiftKey = 768).
        let cmdShift4 = CopyShortcutConfiguration(isEnabled: true, keyCode: 0x15, modifiers: [.command, .shift])
        backend.symbolicConflicts.insert(backend.key(code: 0x15, modifiers: cmdShift4.modifiers.carbonFlags))
        #expect(monitor.register(cmdShift4) == .conflict(.systemShortcut))
        #expect(backend.activeRegistrations.isEmpty)
        #expect(monitor.registeredShortcut == nil)

        // 2. Cross-process exclusive conflict (`eventHotKeyExistsErr`).
        backend.nextRegisterStatus = OSStatus(eventHotKeyExistsErr)
        #expect(monitor.register(CopyShortcutConfiguration()) == .conflict(.alreadyInUse))
        #expect(backend.activeRegistrations.isEmpty)

        // Clearing the conflict allows retry to succeed cleanly.
        backend.nextRegisterStatus = noErr
        #expect(monitor.register(CopyShortcutConfiguration()) == .registered)
        #expect(backend.activeRegistrations.count == 1)

        // 3. Rebinding to an invalid modifier-only key releases the previous shortcut and reports unavailable.
        let modifierOnly = CopyShortcutConfiguration(isEnabled: true, keyCode: 0x3D, modifiers: [.option])
        #expect(monitor.register(modifierOnly) == .unavailable(.invalidShortcut(.modifierOnlyKey)))
        #expect(backend.activeRegistrations.isEmpty)
        #expect(monitor.registeredShortcut == nil)

        // 4. Unexpected OSStatus failure reports `.unavailable(.registrationFailed)`.
        backend.nextRegisterStatus = -50
        #expect(monitor.register(CopyShortcutConfiguration()) == .unavailable(.registrationFailed(status: -50)))
        #expect(backend.activeRegistrations.isEmpty)
    }

    @Test func liveCarbonBackendDispatchesOurIDAndPassesForeignEvents() {
        let clock = ManualClock()
        let monitor = CarbonCopyShortcutMonitor(clock: clock)
        defer { monitor.shutdown() }

        var toggles = 0
        monitor.setTriggerHandler { toggles += 1 }

        // Use an obscure chord (⌃⌥⇧⌘F19) so the test never collides with a developer shortcut.
        let chord = CopyShortcutConfiguration(
            isEnabled: true,
            keyCode: UInt16(kVK_F19),
            modifiers: [.control, .option, .shift, .command]
        )
        let regResult = monitor.register(chord)
        #expect(regResult == .registered)
        let activeID = monitor.activeRegistrationID ?? 0
        #expect(activeID > 0)

        func sendHotKeyEvent(kind: Int, signature: OSType, id: UInt32) -> OSStatus {
            var event: EventRef?
            let createStatus = CreateEvent(
                nil,
                UInt32(kEventClassKeyboard),
                UInt32(kind),
                0,
                EventAttributes(kEventAttributeNone),
                &event
            )
            guard createStatus == noErr, let event else { return createStatus }
            defer { ReleaseEvent(event) }
            var hkID = EventHotKeyID(signature: signature, id: id)
            _ = SetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                MemoryLayout<EventHotKeyID>.size,
                &hkID
            )
            return SendEventToEventTarget(event, GetEventDispatcherTarget())
        }

        // Foreign signature and stale ID must return `eventNotHandledErr` without toggling.
        #expect(sendHotKeyEvent(kind: kEventHotKeyPressed, signature: 0x5445_5354, id: activeID) == OSStatus(eventNotHandledErr))
        #expect(sendHotKeyEvent(kind: kEventHotKeyPressed, signature: CopyShortcutStateMachine.signature, id: activeID &+ 99) == OSStatus(eventNotHandledErr))
        #expect(toggles == 0)

        // Matching press -> handled (`noErr`) and toggles once; repeat + release do not toggle again.
        #expect(sendHotKeyEvent(kind: kEventHotKeyPressed, signature: CopyShortcutStateMachine.signature, id: activeID) == noErr)
        #expect(toggles == 1)
        clock.advance(seconds: 0.05)
        #expect(sendHotKeyEvent(kind: kEventHotKeyPressed, signature: CopyShortcutStateMachine.signature, id: activeID) == noErr)
        #expect(sendHotKeyEvent(kind: kEventHotKeyReleased, signature: CopyShortcutStateMachine.signature, id: activeID) == noErr)
        #expect(toggles == 1)

        clock.advance(seconds: 0.40)
        #expect(sendHotKeyEvent(kind: kEventHotKeyPressed, signature: CopyShortcutStateMachine.signature, id: activeID) == noErr)
        #expect(sendHotKeyEvent(kind: kEventHotKeyReleased, signature: CopyShortcutStateMachine.signature, id: activeID) == noErr)
        #expect(toggles == 2)

        monitor.shutdown()
        // After shutdown, events with the former ID are no longer intercepted.
        #expect(sendHotKeyEvent(kind: kEventHotKeyPressed, signature: CopyShortcutStateMachine.signature, id: activeID) == OSStatus(eventNotHandledErr))
        #expect(toggles == 2)
    }
}

// MARK: - Copy mode vs Enhanced Mode coordination tests

@Suite("InputModeController")
@MainActor
struct InputModeControllerTests {
    @Test func copyModeRegistersDefaultWithoutQueryingAccessibility() {
        let backend = FakeCarbonBackend()
        let copyMonitor = CarbonCopyShortcutMonitor(backend: backend, clock: ManualClock())
        let enhanced = SpyEnhancedHotkeyMonitor()
        let controller = InputModeController(copyHotkeys: copyMonitor, enhancedHotkeys: enhanced)

        var axQueries = 0
        let settings = AppSettings() // copy mode on, ⌃⌥D enabled
        controller.reconcile(settings: settings, isAccessibilityGranted: {
            axQueries += 1
            return false
        }())

        #expect(axQueries == 0)
        #expect(!controller.enhancedActive)
        #expect(enhanced.startCount == 0)
        #expect(controller.copyStatus == .enabled(settings.copyShortcut))
        #expect(copyMonitor.registeredShortcut == settings.copyShortcut)

        // Unrelated settings save does not churn the registration.
        let registerEventsBefore = backend.history.count
        var tweaked = settings
        tweaked.historyRetentionDays = 14
        controller.reconcile(settings: tweaked, isAccessibilityGranted: false)
        #expect(backend.history.count == registerEventsBefore)
    }

    @Test func enhancedModeUnregistersCopyShortcutBeforeStartingEventTapAndRevokedTrustFallsBack() {
        var orderLog: [String] = []
        let backend = FakeCarbonBackend()
        backend.externalLogger = { orderLog.append("copy.\($0)") }
        let copyMonitor = CarbonCopyShortcutMonitor(backend: backend, clock: ManualClock())
        let enhanced = SpyEnhancedHotkeyMonitor()
        enhanced.externalLogger = { orderLog.append($0) }
        let controller = InputModeController(copyHotkeys: copyMonitor, enhancedHotkeys: enhanced)

        var settings = AppSettings()
        // 1. Launch in copy mode: ⌃⌥D registered.
        controller.reconcile(settings: settings, isAccessibilityGranted: false)
        #expect(controller.copyStatus == .enabled(settings.copyShortcut))
        #expect(backend.activeRegistrations.count == 1)

        // 2. Opt into Enhanced Mode with Accessibility granted: copy shortcut unregisters BEFORE
        //    Enhanced Mode starts, preventing duplicate triggers.
        orderLog.removeAll()
        settings.accessibilityEnhancedMode = true
        controller.reconcile(settings: settings, isAccessibilityGranted: true)
        #expect(controller.enhancedActive)
        #expect(controller.copyStatus == .pausedForEnhancedMode)
        #expect(copyMonitor.registeredShortcut == nil)
        #expect(backend.activeRegistrations.isEmpty)
        #expect(orderLog == ["copy.unregister:100", "enhanced.start"])

        // 3. Accessibility revoked while Enhanced Mode is still opted in: event tap stops and
        //    copy-mode shortcut resumes automatically as part of the copy fallback.
        orderLog.removeAll()
        controller.reconcile(settings: settings, isAccessibilityGranted: false)
        #expect(!controller.enhancedActive)
        #expect(controller.copyStatus == .enabled(settings.copyShortcut))
        #expect(copyMonitor.registeredShortcut == settings.copyShortcut)
        #expect(orderLog == ["enhanced.stop", "copy.register:2:6144:id=2"])

        // 4. Event tap creation failure even when AX reports granted also falls back cleanly.
        enhanced.shouldThrow = .tapCreationFailed
        controller.reconcile(settings: settings, isAccessibilityGranted: true)
        #expect(!controller.enhancedActive)
        #expect(controller.copyStatus == .enabled(settings.copyShortcut))

        // 5. Recording a new shortcut suspends registration until finished; shutdown cleans up all.
        controller.reconcile(settings: AppSettings(), isAccessibilityGranted: false, isRecordingShortcut: true)
        #expect(controller.copyStatus == .recording)
        #expect(backend.activeRegistrations.isEmpty)

        controller.reconcile(settings: AppSettings(), isAccessibilityGranted: false, isRecordingShortcut: false)
        #expect(controller.copyStatus == .enabled(CopyShortcutConfiguration()))
        controller.shutdown()
        #expect(controller.copyStatus == .disabled)
        #expect(backend.activeRegistrations.isEmpty)
    }

    @Test func disabledCopyShortcutUnregistersCleanly() {
        let backend = FakeCarbonBackend()
        let copyMonitor = CarbonCopyShortcutMonitor(backend: backend, clock: ManualClock())
        let enhanced = SpyEnhancedHotkeyMonitor()
        let controller = InputModeController(copyHotkeys: copyMonitor, enhancedHotkeys: enhanced)

        var settings = AppSettings()
        controller.reconcile(settings: settings, isAccessibilityGranted: false)
        #expect(backend.activeRegistrations.count == 1)

        settings.copyShortcut.isEnabled = false
        controller.reconcile(settings: settings, isAccessibilityGranted: false)
        #expect(controller.copyStatus == .disabled)
        #expect(backend.activeRegistrations.isEmpty)
    }
}

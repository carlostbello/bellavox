import LVCore
import Testing
@testable import LVInput

@MainActor
struct AdditionalShortcutTests {
    private let dictation = CopyShortcutConfiguration(keyCode: 0x02, modifiers: [.control, .shift])
    private let meeting = CopyShortcutConfiguration(keyCode: 0x2E, modifiers: [.control, .shift])

    @Test func registrationsStayStableAcrossReconciliationAndPause() {
        let dictationMonitor = ShortcutMonitorStub()
        let meetingMonitor = ShortcutMonitorStub()
        let controller = AdditionalShortcutController { $0 == .dictationToggle ? dictationMonitor : meetingMonitor }
        let bindings: [AdditionalShortcut: CopyShortcutConfiguration] = [.dictationToggle: dictation, .meetingToggle: meeting]
        let copy = CopyShortcutConfiguration()
        var received: [AdditionalShortcut] = []
        controller.setTriggerHandler { action, _ in received.append(action) }

        controller.reconcile(bindings: bindings, copyShortcut: copy, paused: false) {}
        let oldMeetingID = meetingMonitor.activeRegistrationID!
        controller.reconcile(bindings: bindings, copyShortcut: copy, paused: false) {}
        #expect(dictationMonitor.registrationCount == 1)
        #expect(meetingMonitor.registrationCount == 1)
        meetingMonitor.fire()
        #expect(received == [.meetingToggle])

        controller.reconcile(bindings: bindings, copyShortcut: copy, paused: true) {}
        #expect(controller.statuses[.meetingToggle] == .paused)
        #expect(!controller.isCurrent(.meetingToggle, registrationID: oldMeetingID))
        meetingMonitor.fire()
        #expect(received == [.meetingToggle])

        controller.reconcile(bindings: [.meetingToggle: meeting], copyShortcut: copy, paused: false) {}
        #expect(controller.statuses[.dictationToggle] == .disabled)
        #expect(controller.statuses[.meetingToggle] == .active)
        #expect(!controller.isCurrent(.meetingToggle, registrationID: oldMeetingID))
        controller.shutdown()
        #expect(meetingMonitor.activeRegistrationID == nil)
    }

    @Test func primaryAndAdditionalConflictsReleaseOldRegistrations() {
        let dictationMonitor = ShortcutMonitorStub()
        let meetingMonitor = ShortcutMonitorStub()
        let controller = AdditionalShortcutController { $0 == .dictationToggle ? dictationMonitor : meetingMonitor }
        let bindings: [AdditionalShortcut: CopyShortcutConfiguration] = [.dictationToggle: dictation, .meetingToggle: meeting]
        controller.reconcile(bindings: bindings, copyShortcut: CopyShortcutConfiguration(), paused: false) {}
        controller.reconcile(bindings: bindings, copyShortcut: meeting, paused: false) {
            #expect(meetingMonitor.registeredShortcut == nil)
        }
        #expect(controller.statuses[.meetingToggle] == .conflictsWithCopyShortcut)
        #expect(dictationMonitor.registrationCount == 1)

        controller.reconcile(bindings: [.dictationToggle: dictation, .meetingToggle: dictation],
                             copyShortcut: CopyShortcutConfiguration(), paused: false) {}
        #expect(controller.statuses[.meetingToggle] == .conflictsWith(.dictationToggle))
        #expect(meetingMonitor.registrationCount == 1)
    }

    @Test func systemConflictsAreRetriedExplicitly() {
        let meetingMonitor = ShortcutMonitorStub()
        meetingMonitor.nextResult = .conflict(.systemShortcut)
        let controller = AdditionalShortcutController { $0 == .meetingToggle ? meetingMonitor : ShortcutMonitorStub() }
        let bindings: [AdditionalShortcut: CopyShortcutConfiguration] = [.meetingToggle: meeting]
        let copy = CopyShortcutConfiguration()
        controller.reconcile(bindings: bindings, copyShortcut: copy, paused: false) {}
        #expect(controller.statuses[.meetingToggle] == .failed(.conflict(.systemShortcut)))
        meetingMonitor.nextResult = .registered
        controller.reconcile(bindings: bindings, copyShortcut: copy, paused: false) {}
        #expect(meetingMonitor.registrationCount == 1)
        controller.reconcile(bindings: bindings, copyShortcut: copy, paused: false, retry: .meetingToggle) {}
        #expect(controller.statuses[.meetingToggle] == .active)
    }

    @Test func enhancedTriggerAndCancelConflicts() {
        let optionChord = CopyShortcutConfiguration(keyCode: 0x2E, modifiers: [.control, .option])
        let escapeChord = CopyShortcutConfiguration(keyCode: KeyCode.escape, modifiers: .control)
        let configuration = HotkeyConfiguration(trigger: .rightOption)
        #expect(AdditionalShortcutController.conflictsWithEnhanced(optionChord, configuration: configuration))
        #expect(AdditionalShortcutController.conflictsWithEnhanced(escapeChord, configuration: configuration))
        #expect(!AdditionalShortcutController.conflictsWithEnhanced(meeting, configuration: configuration))
        #expect(!AdditionalShortcutController.conflictsWithEnhanced(optionChord, configuration: nil))
    }

    @Test func matchingIDsDoNotCrossActionSignatures() {
        var machine = CopyShortcutStateMachine(eventSignature: AdditionalShortcut.meetingToggle.signature)
        machine.activate(registrationID: 1)
        let time = HostTime(nanos: 1_000_000_000)
        for foreignSignature in [CopyShortcutStateMachine.signature, AdditionalShortcut.dictationToggle.signature] {
            #expect(machine.handle(CopyShortcutEvent(kind: .pressed, signature: foreignSignature, registrationID: 1, time: time)) == .notOurs)
        }
        let press = CopyShortcutEvent(kind: .pressed, signature: AdditionalShortcut.meetingToggle.signature, registrationID: 1, time: time)
        #expect(machine.handle(press) == .toggle)
        #expect(machine.handle(press) == .ignored)
        machine.activate(registrationID: 2)
        #expect(machine.handle(press) == .notOurs)
    }

    @Test func meetingCommandIgnoresTransitionsAndTargetsTheRecording() {
        let current = MeetingID()
        let replacement = MeetingID()
        #expect(MeetingShortcutCommand.resolve(recording: nil, transitioning: false) == .start)
        #expect(MeetingShortcutCommand.resolve(recording: nil, transitioning: true) == nil)
        #expect(MeetingShortcutCommand.resolve(recording: current, transitioning: true) == nil)
        let stop = MeetingShortcutCommand.resolve(recording: current, transitioning: false)
        #expect(stop == .stop(current))
        #expect(stop != MeetingShortcutCommand.resolve(recording: replacement, transitioning: false))
        #expect(stop != MeetingShortcutCommand.resolve(recording: nil, transitioning: false))
    }
}

@MainActor
private final class ShortcutMonitorStub: CopyShortcutMonitoring {
    private(set) var registeredShortcut: CopyShortcutConfiguration?
    private(set) var activeRegistrationID: UInt32?
    private(set) var registrationCount: UInt32 = 0
    private var handler: (@MainActor @Sendable () -> Void)?
    var nextResult: CopyShortcutRegistrationResult = .registered

    func setTriggerHandler(_ handler: (@MainActor @Sendable () -> Void)?) { self.handler = handler }

    func register(_ shortcut: CopyShortcutConfiguration) -> CopyShortcutRegistrationResult {
        registrationCount += 1
        if nextResult == .registered {
            registeredShortcut = shortcut
            activeRegistrationID = registrationCount
        }
        return nextResult
    }

    func unregister() {
        registeredShortcut = nil
        activeRegistrationID = nil
    }

    func shutdown() { unregister() }
    func fire() { handler?() }
}

import LVCore
import Testing
@testable import LVInput

/// Exhaustive behaviour of the pure hotkey state machine. Times are seconds from t0.
@Suite struct HotkeyStateMachineTests {
    let t0 = HostTime(nanos: 1_000_000_000)
    func at(_ s: Double) -> HostTime { t0.adding(seconds: s) }

    // Event builders (device-side bits as real keyboards send them).
    func rightOptionDown(_ s: Double, extra: KeyModifiers = []) -> HotkeyEvent {
        HotkeyEvent(kind: .flagsChanged, keyCode: KeyCode.rightOption, modifiers: [.option, .rightOption].union(extra), time: at(s))
    }
    func rightOptionUp(_ s: Double, extra: KeyModifiers = []) -> HotkeyEvent {
        HotkeyEvent(kind: .flagsChanged, keyCode: KeyCode.rightOption, modifiers: extra, time: at(s))
    }
    func key(_ kind: HotkeyEvent.Kind, _ code: UInt16, _ s: Double, mods: KeyModifiers = [], repeat isRepeat: Bool = false, secure: Bool = false) -> HotkeyEvent {
        HotkeyEvent(kind: kind, keyCode: code, modifiers: mods, isAutorepeat: isRepeat, time: at(s), secureInputEnabled: secure)
    }

    func machine(_ configure: (inout HotkeyConfiguration) -> Void = { _ in }) -> HotkeyStateMachine {
        var c = HotkeyConfiguration()
        configure(&c)
        return HotkeyStateMachine(configuration: c)
    }

    /// Enters hands-free mode via a quick tap at 0 / 0.1 s.
    func handsFree() -> HotkeyStateMachine {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        _ = m.handle(rightOptionUp(0.1))
        return m
    }

    // MARK: Push-to-talk / hands-free

    @Test func holdIsPushToTalk() {
        var m = machine()
        let down = m.handle(rightOptionDown(0))
        #expect(down == HotkeyDecision(intents: [.start(at: at(0))]))
        #expect(!down.swallow) // modifier events are never swallowed
        let up = m.handle(rightOptionUp(0.3))
        #expect(up.intents == [.stop(at: at(0.3))])
        #expect(m.state == .finalizing(since: at(0.3)))
    }

    @Test func holdExactlyAtThresholdIsPushToTalk() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        #expect(m.handle(rightOptionUp(0.25)).intents == [.stop(at: at(0.25))])
    }

    @Test func quickTapTogglesHandsFreeAndNextPressStops() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        #expect(m.handle(rightOptionUp(0.1)).intents == [.continueHandsFree])
        #expect(m.state == .handsFree)
        #expect(m.handle(rightOptionDown(5)).intents == [.stop(at: at(5))])
        #expect(m.handle(rightOptionUp(5.1)).intents.isEmpty) // release after stop is ignored
        #expect(m.state == .finalizing(since: at(5)))
    }

    @Test func quickTapWithoutHandsFreeIsDiscarded() {
        var m = machine { $0.tapTogglesHandsFree = false }
        _ = m.handle(rightOptionDown(0))
        #expect(m.handle(rightOptionUp(0.05)).intents == [.cancel(at: at(0.05), discard: true)])
        #expect(m.state == .idle)
    }

    @Test func rapidRepeatStartsNewSessionFromFinalizing() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        _ = m.handle(rightOptionUp(1))
        #expect(m.handle(rightOptionDown(1.2)).intents == [.start(at: at(1.2))])
    }

    @Test func sessionEndedReturnsToIdle() {
        var m = handsFree()
        m.sessionEnded()
        #expect(m.state == .idle)
        #expect(m.handle(rightOptionDown(2)).intents == [.start(at: at(2))])
    }

    @Test func finalizingExpiresSoEscapeIsNotSwallowedForever() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        _ = m.handle(rightOptionUp(1)) // finalizing, coordinator never calls sessionEnded
        let esc = m.handle(key(.keyDown, KeyCode.escape, 1 + HotkeyStateMachine.finalizingTimeoutSeconds + 1))
        #expect(!esc.swallow)
        #expect(esc.intents.isEmpty)
    }

    @Test func otherModifierChangesDoNotToggleTrigger() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        let shift = HotkeyEvent(kind: .flagsChanged, keyCode: 56, modifiers: [.option, .rightOption, .shift], time: at(0.5))
        #expect(m.handle(shift) == .pass)
        #expect(m.state == .pressed(since: at(0)))
    }

    @Test func leftOptionDoesNotTriggerRightOption() {
        var m = machine()
        let left = HotkeyEvent(kind: .flagsChanged, keyCode: KeyCode.leftOption, modifiers: [.option, .leftOption], time: at(0))
        #expect(m.handle(left) == .pass)
        #expect(m.state == .idle)
    }

    @Test func releasingRightWhileLeftHeldStillReleases() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        let stillLeft = HotkeyEvent(kind: .flagsChanged, keyCode: KeyCode.rightOption, modifiers: [.option, .leftOption], time: at(0.4))
        #expect(m.handle(stillLeft).intents == [.stop(at: at(0.4))])
    }

    @Test func genericFlagWithoutDeviceBitsUsesKeyCode() {
        var m = machine()
        let down = HotkeyEvent(kind: .flagsChanged, keyCode: KeyCode.rightOption, modifiers: [.option], time: at(0))
        #expect(m.handle(down).intents == [.start(at: at(0))])
    }

    @Test(arguments: [
        (HotkeyConfiguration.Trigger.rightCommand, KeyCode.rightCommand, KeyModifiers([.command, .rightCommand])),
        (HotkeyConfiguration.Trigger.function, KeyCode.function, KeyModifiers([.function])),
        (HotkeyConfiguration.Trigger.leftControlOption, KeyCode.leftOption, KeyModifiers([.control, .leftControl, .option, .leftOption])),
    ])
    func otherTriggers(trigger: HotkeyConfiguration.Trigger, code: UInt16, mods: KeyModifiers) {
        var m = machine { $0.trigger = trigger }
        #expect(m.handle(HotkeyEvent(kind: .flagsChanged, keyCode: code, modifiers: mods, time: at(0))).intents == [.start(at: at(0))])
        #expect(m.handle(HotkeyEvent(kind: .flagsChanged, keyCode: code, modifiers: [], time: at(1))).intents == [.stop(at: at(1))])
    }

    @Test func leftControlAloneDoesNotTriggerCombo() {
        var m = machine { $0.trigger = .leftControlOption }
        let ctrl = HotkeyEvent(kind: .flagsChanged, keyCode: KeyCode.leftControl, modifiers: [.control, .leftControl], time: at(0))
        #expect(m.handle(ctrl) == .pass)
        #expect(m.state == .idle)
    }

    @Test func chordBeforeThresholdCancelsAndPassesKey() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        let letter = m.handle(key(.keyDown, 0 /* a */, 0.05, mods: [.option, .rightOption]))
        #expect(!letter.swallow)
        #expect(letter.intents == [.cancel(at: at(0.05), discard: true)])
        #expect(m.handle(rightOptionUp(0.1)).intents.isEmpty)
        #expect(m.state == .idle)
    }

    @Test func typingDuringPushToTalkAfterThresholdPasses() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        #expect(m.handle(key(.keyDown, 0, 0.5)) == .pass)
        #expect(m.state == .pressed(since: at(0)))
    }

    // MARK: Escape

    @Test(arguments: ["pressed", "handsFree", "handsFreeMuted", "finalizing"])
    func escapeCancelsEveryActiveState(stateName: String) {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        switch stateName {
        case "handsFree":
            _ = m.handle(rightOptionUp(0.1))
        case "handsFreeMuted":
            _ = m.handle(rightOptionUp(0.1))
            _ = m.handle(key(.keyDown, KeyCode.space, 1))
        case "finalizing":
            _ = m.handle(rightOptionUp(1))
        default:
            break
        }
        let wasMuted = m.isMuted
        let esc = m.handle(key(.keyDown, KeyCode.escape, 2))
        #expect(esc.swallow)
        let expected: [DictationIntent] = wasMuted
            ? [.mute(false, at: at(2)), .cancel(at: at(2), discard: false)]
            : [.cancel(at: at(2), discard: false)]
        #expect(esc.intents == expected)
        #expect(!m.isActive)
        #expect(m.handle(key(.keyDown, KeyCode.escape, 2.1, repeat: true)).swallow)
        #expect(m.handle(key(.keyUp, KeyCode.escape, 2.2)).swallow)
        // The next Escape is a normal key again.
        #expect(m.handle(key(.keyDown, KeyCode.escape, 3)) == .pass)
    }

    @Test func escapeInIdlePasses() {
        var m = machine()
        #expect(m.handle(key(.keyDown, KeyCode.escape, 0)) == .pass)
        #expect(m.handle(key(.keyUp, KeyCode.escape, 0.1)) == .pass)
    }

    @Test func escapeCancelsDisabledPasses() {
        var m = machine { $0.escapeCancels = false }
        _ = m.handle(rightOptionDown(0))
        #expect(m.handle(key(.keyDown, KeyCode.escape, 0.5)) == .pass)
    }

    @Test func escapeWhileTriggerHeldIgnoresTheRelease() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        _ = m.handle(key(.keyDown, KeyCode.escape, 0.5))
        #expect(m.handle(rightOptionUp(0.8)).intents.isEmpty)
        #expect(m.state == .idle)
    }

    // MARK: Hold Space to mute

    @Test func spaceMutesOnlyInHandsFree() {
        var m = handsFree()
        let down = m.handle(key(.keyDown, KeyCode.space, 1))
        #expect(down == HotkeyDecision(swallow: true, intents: [.mute(true, at: at(1))]))
        #expect(m.handle(key(.keyDown, KeyCode.space, 1.5, repeat: true)) == HotkeyDecision(swallow: true))
        let up = m.handle(key(.keyUp, KeyCode.space, 2))
        #expect(up == HotkeyDecision(swallow: true, intents: [.mute(false, at: at(2))]))
        #expect(m.state == .handsFree)
    }

    @Test func spacePassesInIdleAndPushToTalk() {
        var idle = machine()
        #expect(idle.handle(key(.keyDown, KeyCode.space, 0)) == .pass)
        #expect(idle.handle(key(.keyUp, KeyCode.space, 0.1)) == .pass)

        var ptt = machine()
        _ = ptt.handle(rightOptionDown(0))
        #expect(ptt.handle(key(.keyDown, KeyCode.space, 0.5)) == .pass)
        #expect(ptt.handle(key(.keyUp, KeyCode.space, 0.6)) == .pass)
    }

    @Test(arguments: [KeyModifiers.shift, .control, .option, .command, .function])
    func spaceWithModifierPasses(mod: KeyModifiers) {
        var m = handsFree()
        #expect(m.handle(key(.keyDown, KeyCode.space, 1, mods: mod)) == .pass)
        #expect(m.handle(key(.keyUp, KeyCode.space, 1.1, mods: mod)) == .pass)
        #expect(m.state == .handsFree)
    }

    @Test func spaceUnderSecureInputPasses() {
        var m = handsFree()
        #expect(m.handle(key(.keyDown, KeyCode.space, 1, secure: true)) == .pass)
        #expect(m.handle(key(.keyUp, KeyCode.space, 1.1)) == .pass)
    }

    @Test func spaceMuteDisabledPasses() {
        var m = machine { $0.holdSpaceToMute = false }
        _ = m.handle(rightOptionDown(0))
        _ = m.handle(rightOptionUp(0.1))
        #expect(m.handle(key(.keyDown, KeyCode.space, 1)) == .pass)
    }

    @Test func autorepeatSpaceDoesNotStartMute() {
        var m = handsFree()
        #expect(m.handle(key(.keyDown, KeyCode.space, 1, repeat: true)) == .pass)
    }

    @Test func stopWhileMutedClosesMuteFirst() {
        var m = handsFree()
        _ = m.handle(key(.keyDown, KeyCode.space, 1))
        let stop = m.handle(rightOptionDown(2))
        #expect(stop.intents == [.mute(false, at: at(2)), .stop(at: at(2))])
        // The still-held Space's key-up is swallowed (its down was), without a second unmute.
        #expect(m.handle(key(.keyUp, KeyCode.space, 2.5)) == HotkeyDecision(swallow: true))
    }

    @Test func tapDisabledClosesMute() {
        var m = handsFree()
        _ = m.handle(key(.keyDown, KeyCode.space, 1))
        let disabled = m.handle(HotkeyEvent(kind: .tapDisabled, time: at(1.5)))
        #expect(disabled.intents == [.mute(false, at: at(1.5))])
        #expect(m.state == .handsFree)
        #expect(!m.isMuted)
    }

    @Test func tapDisabledWhenNotMutedIsQuiet() {
        var m = handsFree()
        #expect(m.handle(HotkeyEvent(kind: .tapDisabled, time: at(1))) == .pass)
    }

    @Test func otherKeysAlwaysPass() {
        var m = handsFree()
        for code: UInt16 in [0, 1, 36 /* return */, 48 /* tab */, 51 /* delete */] {
            #expect(m.handle(key(.keyDown, code, 1)) == .pass)
            #expect(m.handle(key(.keyUp, code, 1.1)) == .pass)
        }
    }

    @Test func modifierFlagsDecodeFromCGEventBits() {
        // maskAlternate | NX_DEVICERALTKEYMASK | maskCommand | NX_DEVICELCMDKEYMASK
        let m = KeyModifiers(cgEventFlags: 0x0008_0000 | 0x40 | 0x0010_0000 | 0x08)
        #expect(m == [.option, .rightOption, .command, .leftCommand])
    }

    @Test func syntheticTagMatchesDeliveryLiteral() {
        // LVDelivery duplicates this constant; both test targets pin the same literal.
        #expect(SyntheticEventTag.value == 0x4C56_4F49_4345)
    }
}

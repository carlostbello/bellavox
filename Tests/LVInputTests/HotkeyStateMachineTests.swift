import LVCore
import Testing
@testable import LVInput

/// Exhaustive behaviour of the pure hotkey state machine. Times are seconds from t0.
@Suite struct HotkeyStateMachineTests {
    let t0 = HostTime(nanos: 1_000_000_000)
    func at(_ s: Double) -> HostTime { t0.adding(seconds: s) }

    // Event builders (device-side bits as real keyboards send them).
    func rightOptionDown(_ s: Double, extra: KeyModifiers = []) -> HotkeyEvent {
        HotkeyEvent(kind: .flagsChanged, keyCode: KeyCode.rightOption, modifiers: KeyModifiers([.option, .rightOption]).union(extra), time: at(s))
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
        let d1 = m.handle(rightOptionUp(0.25))
        #expect(d1.intents == [.stop(at: at(0.25))])
    }

    @Test func quickTapTogglesHandsFreeAndNextPressStops() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        let d2 = m.handle(rightOptionUp(0.1))
        #expect(d2.intents == [.continueHandsFree])
        #expect(m.state == .handsFree)
        let d3 = m.handle(rightOptionDown(5))
        #expect(d3.intents == [.stop(at: at(5))])
        let d4 = m.handle(rightOptionUp(5.1))
        #expect(d4.intents.isEmpty) // release after stop is ignored
        #expect(m.state == .finalizing(since: at(5)))
    }

    @Test func quickTapWithoutHandsFreeIsDiscarded() {
        var m = machine { $0.tapTogglesHandsFree = false }
        _ = m.handle(rightOptionDown(0))
        let d5 = m.handle(rightOptionUp(0.05))
        #expect(d5.intents == [.cancel(at: at(0.05), discard: true)])
        #expect(m.state == .idle)
    }

    @Test func rapidRepeatStartsNewSessionFromFinalizing() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        _ = m.handle(rightOptionUp(1))
        let d6 = m.handle(rightOptionDown(1.2))
        #expect(d6.intents == [.start(at: at(1.2))])
    }

    @Test func sessionEndedReturnsToIdle() {
        var m = handsFree()
        m.sessionEnded()
        #expect(m.state == .idle)
        let d7 = m.handle(rightOptionDown(2))
        #expect(d7.intents == [.start(at: at(2))])
    }

    // Regression (Neon re-review #3): a pipeline finishing must not clobber a rapid-repeat session.
    @Test func finalizingEndedOnlyLeavesFinalizing() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        _ = m.handle(rightOptionUp(1))           // finalizing
        m.finalizingEnded()
        #expect(m.state == .idle)

        var r = machine()
        _ = r.handle(rightOptionDown(0))
        _ = r.handle(rightOptionUp(1))           // finalizing job 1
        _ = r.handle(rightOptionDown(1.2))       // rapid repeat: job 2 pressed
        r.finalizingEnded()                      // job 1's pipeline ends late
        let up = r.handle(rightOptionUp(2))
        #expect(up.intents == [.stop(at: at(2))]) // job 2 still stops normally

        var h = handsFree()
        h.finalizingEnded()
        #expect(h.state == .handsFree)
    }

    @Test func finalizingExpiresSoEscapeIsNotSwallowedForever() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        _ = m.handle(rightOptionUp(1)) // finalizing, coordinator never calls finalizingEnded()
        let esc = m.handle(key(.keyDown, KeyCode.escape, 1 + HotkeyStateMachine.finalizingTimeoutSeconds + 1))
        #expect(!esc.swallow)
        #expect(esc.intents.isEmpty)
    }

    @Test func otherModifierChangesDoNotToggleTrigger() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        let shift = HotkeyEvent(kind: .flagsChanged, keyCode: 56, modifiers: [.option, .rightOption, .shift], time: at(0.5))
        let d8 = m.handle(shift)
        #expect(d8 == .pass)
        #expect(m.state == .pressed(since: at(0)))
    }

    @Test func leftOptionDoesNotTriggerRightOption() {
        var m = machine()
        let left = HotkeyEvent(kind: .flagsChanged, keyCode: KeyCode.leftOption, modifiers: [.option, .leftOption], time: at(0))
        let d9 = m.handle(left)
        #expect(d9 == .pass)
        #expect(m.state == .idle)
    }

    @Test func releasingRightWhileLeftHeldStillReleases() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        let stillLeft = HotkeyEvent(kind: .flagsChanged, keyCode: KeyCode.rightOption, modifiers: [.option, .leftOption], time: at(0.4))
        let d10 = m.handle(stillLeft)
        #expect(d10.intents == [.stop(at: at(0.4))])
    }

    @Test func shortcutSideSelectsLeftOrEitherModifier() {
        var settings = HotkeyConfiguration()
        settings.shortcutSide = .left
        var left = HotkeyStateMachine(configuration: settings)
        let leftPressed = HotkeyEvent(kind: .flagsChanged, keyCode: KeyCode.leftOption,
                                      modifiers: [.option, .leftOption], time: at(0))
        #expect(left.handle(rightOptionDown(0)) == .pass)
        #expect(left.handle(leftPressed).intents == [.start(at: at(0))])

        settings.shortcutSide = .either
        var either = HotkeyStateMachine(configuration: settings)
        #expect(either.handle(rightOptionDown(0)).intents == [.start(at: at(0))])
        #expect(either.handle(rightOptionUp(0.3, extra: [.option, .leftOption])) == .pass)
        let leftReleased = HotkeyEvent(kind: .flagsChanged, keyCode: KeyCode.leftOption,
                                       modifiers: [], time: at(0.4))
        #expect(either.handle(leftReleased).intents == [.stop(at: at(0.4))])
    }

    @Test func tapModeEntersHandsFreeEvenAfterLongPress() {
        var settings = HotkeyConfiguration()
        settings.shortcutMode = .tap
        var tap = HotkeyStateMachine(configuration: settings)
        #expect(tap.handle(rightOptionDown(0)).intents == [.start(at: at(0))])
        #expect(tap.handle(rightOptionUp(1)).intents == [.continueHandsFree])
        #expect(tap.handle(rightOptionDown(2)).intents == [.stop(at: at(2))])
    }

    @Test func genericFlagWithoutDeviceBitsUsesKeyCode() {
        var m = machine()
        let down = HotkeyEvent(kind: .flagsChanged, keyCode: KeyCode.rightOption, modifiers: [.option], time: at(0))
        let d11 = m.handle(down)
        #expect(d11.intents == [.start(at: at(0))])
    }

    /// One alternative trigger: its configuration value, key code and device modifier bits.
    /// A struct (not a 3-tuple) so the parameterized test never relies on tuple destructuring.
    struct TriggerCase: Sendable {
        let trigger: HotkeyConfiguration.Trigger
        let code: UInt16
        let mods: KeyModifiers
    }

    static let triggerCases: [TriggerCase] = [
        TriggerCase(trigger: .rightCommand, code: KeyCode.rightCommand, mods: KeyModifiers([.command, .rightCommand])),
        TriggerCase(trigger: .function, code: KeyCode.function, mods: KeyModifiers([.function])),
        TriggerCase(trigger: .leftControlOption, code: KeyCode.leftOption, mods: KeyModifiers([.control, .leftControl, .option, .leftOption])),
    ]

    @Test(arguments: HotkeyStateMachineTests.triggerCases)
    func otherTriggers(_ triggerCase: TriggerCase) {
        let code = triggerCase.code
        var m = machine { $0.trigger = triggerCase.trigger }
        let d12 = m.handle(HotkeyEvent(kind: .flagsChanged, keyCode: code, modifiers: triggerCase.mods, time: at(0)))
        #expect(d12.intents == [.start(at: at(0))])
        let d13 = m.handle(HotkeyEvent(kind: .flagsChanged, keyCode: code, modifiers: [], time: at(1)))
        #expect(d13.intents == [.stop(at: at(1))])
    }

    @Test func leftControlAloneDoesNotTriggerCombo() {
        var m = machine { $0.trigger = .leftControlOption }
        let ctrl = HotkeyEvent(kind: .flagsChanged, keyCode: KeyCode.leftControl, modifiers: [.control, .leftControl], time: at(0))
        let d14 = m.handle(ctrl)
        #expect(d14 == .pass)
        #expect(m.state == .idle)
    }

    @Test func chordBeforeThresholdCancelsAndPassesKey() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        let letter = m.handle(key(.keyDown, 0 /* a */, 0.05, mods: [.option, .rightOption]))
        #expect(!letter.swallow)
        #expect(letter.intents == [.cancel(at: at(0.05), discard: true)])
        let d15 = m.handle(rightOptionUp(0.1))
        #expect(d15.intents.isEmpty)
        #expect(m.state == .idle)
    }

    @Test func typingDuringPushToTalkAfterThresholdPasses() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        let d16 = m.handle(key(.keyDown, 0, 0.5))
        #expect(d16 == .pass)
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
        let d17 = m.handle(key(.keyDown, KeyCode.escape, 2.1, repeat: true))
        #expect(d17.swallow)
        let d18 = m.handle(key(.keyUp, KeyCode.escape, 2.2))
        #expect(d18.swallow)
        // The next Escape is a normal key again.
        let d19 = m.handle(key(.keyDown, KeyCode.escape, 3))
        #expect(d19 == .pass)
    }

    @Test func escapeInIdlePasses() {
        var m = machine()
        let d20 = m.handle(key(.keyDown, KeyCode.escape, 0))
        #expect(d20 == .pass)
        let d21 = m.handle(key(.keyUp, KeyCode.escape, 0.1))
        #expect(d21 == .pass)
    }

    @Test func escapeCancelsDisabledPasses() {
        var m = machine { $0.escapeCancels = false }
        _ = m.handle(rightOptionDown(0))
        let d22 = m.handle(key(.keyDown, KeyCode.escape, 0.5))
        #expect(d22 == .pass)
    }

    @Test func escapeWhileTriggerHeldIgnoresTheRelease() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        _ = m.handle(key(.keyDown, KeyCode.escape, 0.5))
        let d23 = m.handle(rightOptionUp(0.8))
        #expect(d23.intents.isEmpty)
        #expect(m.state == .idle)
    }

    // MARK: Hold Space to mute

    @Test func spaceMutesOnlyInHandsFree() {
        var m = handsFree()
        let down = m.handle(key(.keyDown, KeyCode.space, 1))
        #expect(down == HotkeyDecision(swallow: true, intents: [.mute(true, at: at(1))]))
        let d24 = m.handle(key(.keyDown, KeyCode.space, 1.5, repeat: true))
        #expect(d24 == HotkeyDecision(swallow: true))
        let up = m.handle(key(.keyUp, KeyCode.space, 2))
        #expect(up == HotkeyDecision(swallow: true, intents: [.mute(false, at: at(2))]))
        #expect(m.state == .handsFree)
    }

    @Test func spacePassesInIdleAndPushToTalk() {
        var idle = machine()
        let d25 = idle.handle(key(.keyDown, KeyCode.space, 0))
        #expect(d25 == .pass)
        let d26 = idle.handle(key(.keyUp, KeyCode.space, 0.1))
        #expect(d26 == .pass)

        var ptt = machine()
        _ = ptt.handle(rightOptionDown(0))
        let d27 = ptt.handle(key(.keyDown, KeyCode.space, 0.5))
        #expect(d27 == .pass)
        let d28 = ptt.handle(key(.keyUp, KeyCode.space, 0.6))
        #expect(d28 == .pass)
    }

    @Test(arguments: [KeyModifiers.shift, .control, .option, .command, .function])
    func spaceWithModifierPasses(mod: KeyModifiers) {
        var m = handsFree()
        let d29 = m.handle(key(.keyDown, KeyCode.space, 1, mods: mod))
        #expect(d29 == .pass)
        let d30 = m.handle(key(.keyUp, KeyCode.space, 1.1, mods: mod))
        #expect(d30 == .pass)
        #expect(m.state == .handsFree)
    }

    @Test func spaceUnderSecureInputPasses() {
        var m = handsFree()
        let d31 = m.handle(key(.keyDown, KeyCode.space, 1, secure: true))
        #expect(d31 == .pass)
        let d32 = m.handle(key(.keyUp, KeyCode.space, 1.1))
        #expect(d32 == .pass)
    }

    @Test func spaceMuteDisabledPasses() {
        var m = machine { $0.holdSpaceToMute = false }
        _ = m.handle(rightOptionDown(0))
        _ = m.handle(rightOptionUp(0.1))
        let d33 = m.handle(key(.keyDown, KeyCode.space, 1))
        #expect(d33 == .pass)
    }

    @Test func autorepeatSpaceDoesNotStartMute() {
        var m = handsFree()
        let d34 = m.handle(key(.keyDown, KeyCode.space, 1, repeat: true))
        #expect(d34 == .pass)
    }

    @Test func stopWhileMutedClosesMuteFirst() {
        var m = handsFree()
        _ = m.handle(key(.keyDown, KeyCode.space, 1))
        let stop = m.handle(rightOptionDown(2))
        #expect(stop.intents == [.mute(false, at: at(2)), .stop(at: at(2))])
        // The still-held Space's key-up is swallowed (its down was), without a second unmute.
        let d35 = m.handle(key(.keyUp, KeyCode.space, 2.5))
        #expect(d35 == HotkeyDecision(swallow: true))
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
        let d36 = m.handle(HotkeyEvent(kind: .tapDisabled, time: at(1)))
        #expect(d36 == .pass)
    }

    @Test func otherKeysAlwaysPass() {
        var m = handsFree()
        for code: UInt16 in [0, 1, 36 /* return */, 48 /* tab */, 51 /* delete */] {
            let d37 = m.handle(key(.keyDown, code, 1))
            #expect(d37 == .pass)
            let d38 = m.handle(key(.keyUp, code, 1.1))
            #expect(d38 == .pass)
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

    // MARK: Long-dictation cancel confirmation

    @Test func shortDictationCancelsOnFirstEsc() {
        var m = handsFree()
        let d = m.handle(key(.keyDown, KeyCode.escape, 5))
        #expect(d == HotkeyDecision(swallow: true, intents: [.cancel(at: at(5), discard: false)]))
    }

    @Test func longDictationNeedsSecondEscWithinWindow() {
        var m = handsFree()
        let first = m.handle(key(.keyDown, KeyCode.escape, 20))
        #expect(first == HotkeyDecision(swallow: true, intents: [.cancelArmed(at: at(20))]))
        #expect(m.state == .handsFree)
        #expect(m.isCancelArmed(at: at(21)))
        #expect(m.handle(key(.keyUp, KeyCode.escape, 20.1)).swallow)
        let second = m.handle(key(.keyDown, KeyCode.escape, 21))
        #expect(second == HotkeyDecision(swallow: true, intents: [.cancel(at: at(21), discard: false)]))
        #expect(m.state == .idle)
    }

    @Test func armedEscExpires() {
        var m = handsFree()
        _ = m.handle(key(.keyDown, KeyCode.escape, 20))
        _ = m.handle(key(.keyUp, KeyCode.escape, 20.1))
        let late = m.handle(key(.keyDown, KeyCode.escape, 30))
        #expect(late.intents == [.cancelArmed(at: at(30))])
    }

    @Test func confirmationCanBeDisabled() {
        var m = machine { $0.confirmLongCancel = false }
        _ = m.handle(rightOptionDown(0))
        _ = m.handle(rightOptionUp(0.1))
        let d = m.handle(key(.keyDown, KeyCode.escape, 60))
        #expect(d.intents == [.cancel(at: at(60), discard: false)])
    }

    // MARK: Paste Last picker shortcut

    @Test func optionShiftVDeliversTapAndHoldEdgesAndIsSwallowed() {
        var m = machine()
        let down = m.handle(key(.keyDown, KeyCode.v, 1, mods: [.option, .shift, .leftOption]))
        #expect(down == HotkeyDecision(swallow: true, intents: [.pasteLastShortcut(.pressed(at: at(1)))]))
        #expect(m.handle(key(.keyDown, KeyCode.v, 1.1, mods: [.option, .shift], repeat: true)).swallow)
        #expect(m.handle(key(.keyUp, KeyCode.v, 1.15, mods: [.option, .shift])) ==
            HotkeyDecision(swallow: true, intents: [.pasteLastShortcut(.released(held: false))]))
        _ = m.handle(key(.keyDown, KeyCode.v, 1.5, mods: [.option, .shift]))
        #expect(m.handle(key(.keyUp, KeyCode.v, 1.8, mods: [.option, .shift])) ==
            HotkeyDecision(swallow: true, intents: [.pasteLastShortcut(.released(held: true))]))
        #expect(m.handle(key(.keyDown, KeyCode.v, 2)) == .pass)
    }

    @Test func otherChordsWithVPass() {
        var m = machine()
        #expect(m.handle(key(.keyDown, KeyCode.v, 1, mods: [.command])) == .pass)
        #expect(m.handle(key(.keyDown, KeyCode.v, 2, mods: [.option, .shift, .command])) == .pass)
        #expect(m.handle(key(.keyDown, KeyCode.v, 3, mods: [.option])) == .pass)
        var off = machine { $0.pasteLastPickerShortcut = false }
        #expect(off.handle(key(.keyDown, KeyCode.v, 1, mods: [.option, .shift])) == .pass)
    }

    @Test func pickerShortcutWithRightOptionTriggerCancelsTheBlip() {
        var m = machine()
        _ = m.handle(rightOptionDown(0, extra: [.shift]))
        let d = m.handle(key(.keyDown, KeyCode.v, 0.1, mods: [.option, .rightOption, .shift]))
        #expect(d == HotkeyDecision(swallow: true, intents: [.cancel(at: at(0.1), discard: true), .pasteLastShortcut(.pressed(at: at(0.1)))]))
        #expect(m.state == .chordSuppressed)
    }

    @Test func pickerShortcutDuringPushToTalkPasses() {
        var m = machine()
        _ = m.handle(rightOptionDown(0))
        #expect(m.handle(key(.keyDown, KeyCode.v, 1, mods: [.option, .rightOption, .shift])) == .pass)
    }

    @Test func releasingADictationModifierFinishesThePickerChordOnlyOnce() {
        var m = machine()
        _ = m.handle(rightOptionDown(0, extra: [.shift]))
        _ = m.handle(key(.keyDown, KeyCode.v, 0.1, mods: [.option, .rightOption, .shift]))
        #expect(m.handle(rightOptionUp(0.2)).intents == [.pasteLastShortcut(.released(held: false))])
        #expect(m.handle(key(.keyUp, KeyCode.v, 0.3)) == HotkeyDecision(swallow: true))
    }

    @Test func nextPickerChordDoesNotStartADictationWhileBrowsing() {
        var m = machine()
        m.pickerVisible = true
        #expect(m.handle(rightOptionDown(0)) == .pass)
        #expect(m.handle(key(.keyDown, KeyCode.v, 0.1, mods: [.option, .rightOption, .shift])).intents ==
            [.pasteLastShortcut(.pressed(at: at(0.1)))])
        #expect(m.handle(key(.keyDown, KeyCode.escape, 0.15)).intents == [.pasteLastShortcut(.cancelled)])
        #expect(m.handle(rightOptionUp(0.2)) == .pass)
    }


    @Test func clickBeforeReleasingPasteLastCancelsWithoutSwallowingTheClick() {
        var m = machine()
        _ = m.handle(key(.keyDown, KeyCode.v, 1, mods: [.option, .shift]))
        let click = m.handle(HotkeyEvent(kind: .mouseDown, time: at(1.1)))
        #expect(click == HotkeyDecision(intents: [.pasteLastShortcut(.cancelled)]))
        #expect(m.handle(key(.keyUp, KeyCode.v, 1.12)) == HotkeyDecision(swallow: true))
    }

}

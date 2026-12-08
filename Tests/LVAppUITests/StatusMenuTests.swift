import LVAppUI
import LVCore
import Testing

struct StatusMenuTests {
    @Test func idleMenuHasOnlyApplicableRowsInHexOrder() {
        let menu = StatusMenu()
        #expect(menu.visibleRows == [.recordMeeting, .meetingDivider, .pasteLast, .copyMeeting,
            .speechModel, .appDivider, .settings, .quit])
        #expect(Set(StatusMenu.order).count == StatusMenu.order.count)
    }

    @Test func dictationAndPauseFollowLabsAndRuntimeState() {
        var menu = StatusMenu()
        #expect(!menu[.dictate].visible && !menu[.pause].visible)
        menu.labs[.dictate] = true
        menu.labs[.pause] = true
        menu.dictation = .recording
        #expect(menu[.dictate].enabled)
        #expect(menu[.dictate].title == "Stop Dictation")
        #expect(menu[.pause].title == "Pause BellaVox")
        menu.listenerRunning = false
        menu.paused = true
        #expect(menu[.dictate].enabled)
        #expect(menu[.dictate].title == "Stop Dictation")
        menu.dictation = .processing
        #expect(menu[.dictate].title == "Start Dictation")
        #expect(!menu[.dictate].enabled)
        #expect(menu[.pause].title == "Resume BellaVox")
    }

    @Test func calendarDistinguishesUnavailableEmptyAndUnjoinable() {
        var menu = StatusMenu()
        #expect(!menu[.upcoming].visible)
        menu.events = []
        #expect(menu.visibleRows.starts(with: [.upcoming, .noUpcoming, .calendarDivider]))
        #expect(!menu[.noUpcoming].enabled)
        menu.events = [.init("Now · 10:00–10:30  Design review", canJoin: true),
                       .init("10:30–11:00  Standup", canJoin: false)]
        #expect(menu.visibleRows.starts(with: [.upcoming, .event(0), .event(1), .calendarDivider]))
        #expect(menu[.event(0)].enabled && !menu[.event(1)].enabled)
    }

    @Test func meetingStatesKeepOnlyTheRelevantActionsVisible() {
        var menu = StatusMenu()
        menu.meetingsEnabled = false
        menu.labs[.hideMenuBarIcon] = true
        #expect(!menu.iconShown && !menu[.copyMeeting].visible)
        menu.meeting = .starting
        #expect(menu.iconShown && menu[.copyMeeting].visible)
        #expect(menu[.meetingStatus].title == "Starting meeting recording…")
        menu.labs[.muteMeeting] = true
        menu.meeting = .recording(title: "Planning", elapsed: "12:34", muted: true,
                                  silent: true, canMute: true, hasSections: true)
        #expect(menu.visibleRows.starts(with: [.meetingStatus, .stopMeeting, .muteMeeting, .copySection, .meetingDivider]))
        #expect(menu[.meetingStatus].title == "Recording · Planning · 12:34 · Microphone muted")
        #expect(menu[.muteMeeting].title == "Unmute Microphone")
        menu.meeting = .stopping
        #expect(menu[.meetingStatus].enabled)
        #expect(menu[.meetingStatus].title == "Stopping…")
        #expect(!menu[.stopMeeting].visible && !menu[.recordMeeting].visible)
        menu.meeting = .transcribing
        #expect(menu[.meetingStatus].title == "Transcribing meeting…")
        #expect(menu.iconShown)
    }

    @Test func optionalSubmenusAndRecordedAudioHaveDistinctRules() {
        var menu = StatusMenu()
        menu.labs[.recent] = true
        menu.labs[.vocabulary] = true
        menu.audioCopyEnabled = true
        #expect(!menu[.copyRecent].visible)
        #expect(menu[.vocabulary].visible)
        #expect(!menu[.copyAudio].enabled)
        menu.hasHistory = true
        menu.hasAudio = true
        #expect(menu[.copyRecent].visible && menu[.copyAudio].enabled)
        #expect(StatusMenu.recentTitle("  Hello\nthere,\n\n world  ") == "Hello there, world")
        #expect(StatusMenu.recentTitle("A long dictation that goes on\nand on well past what fits on one menu line") ==
                "A long dictation that goes on and on well past…")
    }

    @Test func onlyPasteLastSettingsAndQuitHaveKeyEquivalents() {
        var menu = StatusMenu()
        #expect(menu[.pasteLast].title == "Paste Last Dictation")
        #expect(menu.keyEquivalent(for: .settings) == ",")
        #expect(menu.keyEquivalent(for: .quit) == "q")
        #expect(menu.keyEquivalent(for: .dictate) == nil)
        #expect(menu.keyEquivalent(for: .pasteLast) == nil)
        menu.pasteLastBound = true
        #expect(menu.keyEquivalent(for: .pasteLast) == "v")
    }
}

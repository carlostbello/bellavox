import LVAppUI
import LVCore
import Testing

struct StatusMenuTests {
    @Test func idleMenuHasOnlyApplicableRowsInOrder() {
        let menu = StatusMenu()
        #expect(menu.visibleRows == [.recordMeeting, .meetingDivider, .dictate,
            .speechModel, .vocabulary, .appDivider, .history, .meetings, .settings, .quit])
        #expect(Set(StatusMenu.order).count == StatusMenu.order.count)
    }

    @Test func recordingDictationOffersStopAndCancel() {
        var menu = StatusMenu()
        menu.dictation = .recording
        menu.speechReady = false
        #expect(menu[.dictate].enabled)
        #expect(menu[.dictate].title == "Stop Dictation")
        #expect(menu.visibleRows.starts(with: [.recordMeeting, .meetingDivider, .dictate, .cancelDictation]))
        menu.dictation = .processing
        #expect(!menu[.dictate].enabled)
    }

    @Test func meetingShowsUpcomingRecordingActionsAndPreviousTranscript() {
        var menu = StatusMenu()
        menu.events = ["10:00 · Design review", "10:30 · Standup"]
        menu.meeting = .recording(title: "Planning", elapsed: "12:34", muted: true, canMute: true, hasSections: true)
        menu.hasMeetingTranscript = true
        #expect(menu.visibleRows == [.upcoming, .event(0), .event(1), .calendarDivider,
            .meetingStatus, .stopMeeting, .muteMeeting, .copySection, .meetingDivider,
            .dictate, .copyMeeting, .speechModel, .vocabulary, .appDivider, .history, .meetings, .settings, .quit])
        #expect(menu[.meetingStatus].title == "Recording · Planning · 12:34 · Microphone muted")
        #expect(menu[.muteMeeting].title == "Unmute Microphone")
        menu.meeting = .stopping
        #expect(menu.visibleRows.starts(with: [.upcoming, .event(0), .event(1), .calendarDivider, .meetingStatus, .meetingDivider]))
        #expect(!menu[.meetingStatus].enabled)
    }

    @Test func warningAndHistoryActionsAppearOnlyWhenRelevant() {
        var menu = StatusMenu()
        menu.warning = "Speech model needed"
        menu.speechReady = false
        menu.hasHistory = true
        #expect(menu.visibleRows == [.warning, .recordMeeting, .meetingDivider, .dictate,
            .copyRecent, .browseHistory, .speechModel, .vocabulary, .appDivider, .history, .meetings, .settings, .quit])
        #expect(menu[.warning].enabled)
        #expect(!menu[.dictate].enabled)
        #expect(menu[.browseHistory].title == "Copy from History…")
    }

    @Test func shortcutHintsUseTheRegisteredChordAndSavedEnhancedTrigger() {
        var menu = StatusMenu()
        var settings = AppSettings()
        settings.copyShortcut = CopyShortcutConfiguration(keyCode: 0x50, modifiers: [.control, .option, .shift])
        menu.shortcuts = MenuShortcuts(settings: settings, copyStatus: .enabled(settings.copyShortcut))
        #expect(menu[.dictate].title == "Start Dictation  ⌃⌥⇧F19")

        settings.hotkey.trigger = .rightCommand
        menu.hasResult = true
        menu.shortcuts = MenuShortcuts(settings: settings, enhanced: true, hotkeyActive: true)
        #expect(menu[.dictate].title == "Start Dictation  Right Command")
        #expect(menu[.pasteLast].title == "Paste Last  ⌥⇧V")
        settings.hotkey.pasteLastPickerShortcut = false
        menu.shortcuts = MenuShortcuts(settings: settings, enhanced: true, hotkeyActive: true)
        #expect(menu[.pasteLast].title == "Paste Last")
        #expect(menu[.pasteLast].visible)
    }
}

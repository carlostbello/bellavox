import AppKit
import LVCore
import SwiftUI

struct DesktopLabsView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader("Labs")
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 20) {
                        ForEach(DesktopLabRow.sections, id: \.title) { section in
                            SettingsGroup(title: section.title) {
                                ForEach(section.rows) { lab in
                                    SettingsRow(lab.title, detail: lab.detail, icon: lab.icon) {
                                        Toggle(lab.title, isOn: $model.settings.desktopLabs[lab.id])
                                            .labelsHidden()
                                            .toggleStyle(.switch)
                                    }
                                    .id(lab.title)
                                }
                            }
                        }
                    }
                    .padding(16)
                }
                .onChange(of: model.windows.navigation.settingsAnchor, initial: true) { _, anchor in
                    if let anchor { proxy.scrollTo(anchor, anchor: .top) }
                }
            }
        }
    }
}

struct DesktopLabRow: Identifiable {
    let id: DesktopLabs.Feature
    let title: String
    let detail: String
    let icon: String

    static let sections: [(title: String, rows: [Self])] = [
        ("Dictation", [
            Self(id: .longDictation, title: "Longer dictations", detail: "Allow up to 30 minutes instead of 5 for new dictations. Longer recordings use more memory and take longer to transcribe.", icon: "timer"),
            Self(id: .liveDictation, title: "Live dictation preview", detail: "Show provisional words while you speak. Only the final text is copied or pasted.", icon: "text.bubble"),
            Self(id: .spokenStop, title: "Spoken stop", detail: "Say “over and out” and pause during hands-free dictation. Per-app phrases need at least two words. You can still stop with the shortcut.", icon: "stop.circle"),
        ]),
        ("Meetings", [
            Self(id: .speakerphone, title: "Reduce speakerphone duplicates", detail: "Compare microphone speech with call audio. Repeated phrases may be hidden, and finalization takes longer. Raw tracks are unchanged.", icon: "speaker.wave.2"),
            Self(id: .referenceReduction, title: "Recover overlapping speech", detail: "Try removing a delayed copy of call audio before microphone transcription. Includes duplicate filtering. May miss replies or change words. Keeps original tracks.", icon: "waveform.path"),
            Self(id: .excludeDictation, title: "Exclude dictation from meeting mic", detail: "Silence the meeting microphone during new dictations. System audio continues. This does not mute your call.", icon: "mic.slash"),
        ]),
        ("Local tools", [
            Self(id: .annotate, title: "Annotate screenshots", detail: "Mark up a screenshot from the menu bar and choose what to share.", icon: "pencil.tip"),
            Self(id: .localControl, title: "Local app control", detail: "Allow local tools to request app status and open windows through lvtool.", icon: "terminal"),
        ]),
        ("Menu bar", menuRows),
    ]

    static let all = sections.flatMap(\.rows)

    private static let menuRows = [
        Self(id: .dictate, title: "Dictate from menu bar", detail: "Add Start Dictation to the menu bar, for when the shortcut doesn't reach BellaVox", icon: "waveform"),
        Self(id: .pause, title: "Pause from menu bar", detail: "Add Pause BellaVox to the menu bar. While paused, BellaVox ignores its shortcuts so other apps get the keys", icon: "pause.circle"),
        Self(id: .upcoming, title: "Upcoming meetings in menu bar", detail: "Show your next calendar meetings in the menu bar menu. Choosing one with a call link opens it. That click doesn't start a recording.", icon: "calendar"),
        Self(id: .recent, title: "Copy recent dictations", detail: "Copy one of your last five dictations from the menu bar, under Paste Last Dictation", icon: "doc.on.doc"),
        Self(id: .copyAudio, title: "Copy dictation audio", detail: "Copy a kept dictation’s audio as a file from History, the menu bar, or the tray. Needs Keep recordings.", icon: "speaker.wave.2"),
        Self(id: .vocabulary, title: "Vocabulary menu", detail: "Add terms to Vocabulary from the menu bar, or open the Vocabulary sheet", icon: "book"),
        Self(id: .muteMeeting, title: "Mute the microphone while recording", detail: "Adds a mute button to meeting recordings. BellaVox keeps recording the call's audio but leaves out your microphone until you unmute.", icon: "mic.slash"),
        Self(id: .hideMeetingTimer, title: "Hide meeting timer in menu bar", detail: "Show only BellaVox's recording icon in the menu bar while a meeting records, without the elapsed time beside it", icon: "timer"),
        Self(id: .hideMenuBarIcon, title: "Hide menu bar icon", detail: "Hide BellaVox's icon from the menu bar. Shortcuts keep working. Open BellaVox again from Finder or Spotlight for Settings.", icon: "menubar.rectangle"),
    ]
}

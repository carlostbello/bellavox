import AppKit
import LVCore
import SwiftUI

struct DesktopLabsView: View {
    @Bindable var model: AppModel
    let labs = DesktopLabRow.all

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader("Labs")
            ScrollViewReader { proxy in
                ScrollView {
                    SettingsGroup {
                        ForEach(labs) { lab in
                            SettingsRow(lab.title, detail: lab.detail, icon: lab.icon) {
                                Toggle(lab.title, isOn: $model.settings.desktopLabs[lab.id])
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                            }
                            .id(lab.title)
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

    static let all = [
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

struct WhatsNewView: View {
    var body: some View {
        VStack(spacing: 0) {
            PaneHeader("What's new")
            ScrollView {
                SettingsGroup(title: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "BellaVox") {
                    SettingsRow("General settings", detail: "Find shortcuts, dictation output, history retention, and application settings in General.", icon: "gearshape") { EmptyView() }
                    SettingsRow("Dictation recordings", detail: "Keep dictation audio to play it back or transcribe it again from History.", icon: "waveform") { EmptyView() }
                }
                .padding(16)
            }
        }
    }
}

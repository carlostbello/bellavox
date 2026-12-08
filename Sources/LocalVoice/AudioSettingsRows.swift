import LVCapture
import LVCore
import SwiftUI

struct MicrophoneSettingsRows: View {
    @Bindable var model: AppModel

    private var devices: MicrophoneDevices { model.microphoneDevices }
    private var route: MicrophoneDevices.Route { devices.resolve(MicrophoneSelection(model.settings)) }
    private var defaultRoute: MicrophoneDevices.Route {
        devices.resolve(MicrophoneSelection(avoidBluetooth: model.settings.avoidBluetoothMicrophone))
    }

    private var note: String? {
        if route.missingSelection, let saved = model.settings.microphoneName {
            return "\(saved) isn't connected. Using your Mac's input."
        }
        if let builtIn = route.lidDisabled {
            if let input = route.input {
                return "\(builtIn.name) is off while the lid is closed, so BellaVox listens to \(input.name)"
            }
            return "\(builtIn.name) is off while the lid is closed"
        }
        if let bluetooth = route.bypassedBluetooth, let input = route.input {
            return "\(bluetooth.name) is Bluetooth, so BellaVox listens to \(input.name)"
        }
        return nil
    }

    var body: some View {
        SettingsRow("Microphone", detail: note, icon: "mic") {
            HStack(spacing: 5) {
                MicrophoneLevelBars(recorder: model.services.recorder)
                    .accessibilityHidden(true)
                Menu {
                    choice(defaultRoute.input.map { "System default · \($0.name)" } ?? "System default", device: nil)
                    ForEach(devices.menuInputs) { device in
                        let label = devices.isOffWithLidClosed(device)
                            ? "\(device.name) · off while the lid is closed" : device.name
                        choice(label, device: device)
                    }
                    if route.missingSelection, let saved = model.settings.microphoneName {
                        Label("\(saved) · not connected", systemImage: "checkmark")
                            .disabled(true)
                    }
                } label: {
                    Text(route.input?.name ?? "System default")
                        .lineLimit(1)
                }
                .accessibilityLabel("Microphone")
                .accessibilityValue(route.input?.name ?? "System default")
                .fixedSize()
            }
        }
        .id("Microphone input")

        SettingsRow("Turn off the mic when not dictating", detail: releaseDescription, icon: "mic.slash") {
            Toggle("Turn off the mic when not dictating", isOn: $model.settings.releaseMicrophoneWhileIdle)
                .labelsHidden()
                .toggleStyle(.switch)
        }
    }

    private var releaseDescription: String {
        model.settings.releaseMicrophoneWhileIdle
            ? "The mic opens only while you dictate. The first moment can be clipped."
            : "The mic stays ready so dictation starts instantly. Your system shows it in use."
    }

    private func choice(_ label: String, device: MicrophoneDevice?) -> some View {
        Button {
            model.settings.microphoneUID = device?.id
            model.settings.microphoneName = device?.name
            model.persistSettings()
        } label: {
            if model.settings.microphoneUID == device?.id {
                Label(label, systemImage: "checkmark")
            } else {
                Text(label)
            }
        }
    }
}

private struct MicrophoneLevelBars: View {
    let recorder: MicrophoneRecorder

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 30)) { _ in
            let rms = min(1, Double(recorder.currentLevel()) * 3)
            let level = (rms * 6).rounded() / 6
            HStack(spacing: 2) {
                ForEach([0.6, 1.0, 0.75], id: \.self) { weight in
                    Capsule()
                        .fill(level > 0 ? Color.primary : Color.secondary)
                        .frame(width: 2, height: (2 + weight * 4 + level * weight * 8).rounded())
                }
            }
            .frame(width: 14, height: 14)
        }
    }
}

struct BluetoothMicrophoneSettingsRow: View {
    @Bindable var model: AppModel

    var body: some View {
        SettingsRow("Use the Mac's microphone instead of Bluetooth",
                    detail: "Keeps AirPods and other headsets out of call-quality audio", icon: "headphones") {
            Toggle("Use the Mac's microphone instead of Bluetooth", isOn: $model.settings.avoidBluetoothMicrophone)
                .labelsHidden()
                .toggleStyle(.switch)
        }
    }
}

struct SoundSettingsRows: View {
    @Bindable var model: AppModel

    var body: some View {
        SettingsRow("Sound effects", icon: "speaker.wave.2") {
            Toggle("Sound effects", isOn: $model.settings.soundEffects)
                .labelsHidden()
                .toggleStyle(.switch)
        }
        .id("Sound effects")

        SettingsRow("Sounds", icon: "music.note") {
            Menu {
                ForEach(DictationSoundSet.available, id: \.self) { set in
                    Button {
                        model.settings.soundTheme = set
                        model.persistSettings()
                        model.services.soundPlayer.audition(set)
                    } label: {
                        if model.settings.soundTheme.playing == set {
                            Label(set.name, systemImage: "checkmark")
                        } else {
                            Text(set.name)
                        }
                    }
                }
            } label: {
                Text(model.settings.soundTheme.playing.name)
            }
            .accessibilityLabel("Sounds")
            .accessibilityValue(model.settings.soundTheme.playing.name)
            .fixedSize()
        }
        .onDisappear { model.services.soundPlayer.stopAudition() }
    }
}

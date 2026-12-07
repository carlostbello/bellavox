import AppKit
import AudioToolbox
import CoreAudio
import LVCore

/// Serializes the output effect of each dictation with its restoration. Core Audio
/// and Apple Events run off the main thread and off the keyboard event tap.
@MainActor
final class RecordingAudioEnvironment {
    private var pending: Task<Restoration?, Never>?
    private var generation = 0
    var hasPendingEffect: Bool { pending != nil }

    func begin(_ behavior: RecordingAudioBehavior, volume: Double) {
        guard behavior != .doNothing else { return }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let previous = pending
        generation += 1
        pending = Task.detached {
            let restoration = await previous?.value
            restoration?.restore(running: running)
            switch behavior {
            case .mute: return Restoration.volume(multiplier: 0)
            case .lowerAudio: return Restoration.volume(multiplier: Float(volume))
            case .pauseMedia: return Restoration.pause(running: running)
            case .doNothing: return nil
            }
        }
    }

    func end() {
        guard let previous = pending else { return }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        generation += 1
        let ending = generation
        let task = Task.detached {
            let restoration = await previous.value
            restoration?.restore(running: running)
            return nil as Restoration?
        }
        pending = task
        Task {
            _ = await task.value
            if generation == ending { pending = nil }
        }
    }

    func flush() async {
        _ = await pending?.value
    }
}

private enum Restoration: Sendable {
    case volume(device: AudioDeviceID, original: Float32, temporary: Float32)
    case media([Player])

    static func volume(multiplier: Float32) -> Self? {
        var device = AudioDeviceID(0)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout.size(ofValue: device))
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != 0, let original = readVolume(device: device), original > 0 else { return nil }
        let temporary = original * multiplier
        guard writeVolume(temporary, device: device), let actual = readVolume(device: device) else { return nil }
        return .volume(device: device, original: original, temporary: actual)
    }

    static func pause(running: Set<String>) -> Self? {
        let paused = Player.allCases.filter { running.contains($0.rawValue) && $0.pause() }
        return paused.isEmpty ? nil : .media(paused)
    }

    func restore(running: Set<String>) {
        switch self {
        case let .volume(device, original, temporary):
            if let current = Self.readVolume(device: device), abs(current - temporary) < 0.001 {
                _ = Self.writeVolume(original, device: device)
            }
        case .media(let players):
            for player in players where running.contains(player.rawValue) { player.resume() }
        }
    }

    private static var volumeAddress: AudioObjectPropertyAddress {
        .init(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
              mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    }

    private static func readVolume(device: AudioDeviceID) -> Float32? {
        var address = volumeAddress
        var value: Float32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: value))
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private static func writeVolume(_ value: Float32, device: AudioDeviceID) -> Bool {
        var address = volumeAddress
        var value = value
        let size = UInt32(MemoryLayout.size(ofValue: value))
        return AudioObjectSetPropertyData(device, &address, 0, nil, size, &value) == noErr
    }

    enum Player: String, CaseIterable, Sendable {
        case music = "com.apple.Music"
        case spotify = "com.spotify.client"
        case vlc = "org.videolan.vlc"

        private var playing: String { self == .vlc ? "playing" : "player state is playing" }

        func pause() -> Bool {
            execute("""
                if \(playing) then
                    pause
                    return true
                end if
                """)
        }

        func resume() {
            _ = execute("if not (\(playing)) then play")
        }

        private func execute(_ command: String) -> Bool {
            // Scope the command to these known players, and never launch a player that quit.
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            task.arguments = ["-e", """
                with timeout of 2 seconds
                    if application id "\(rawValue)" is running then
                        tell application id "\(rawValue)"
                            \(command)
                        end tell
                    end if
                end timeout
                return false
                """]
            let output = Pipe()
            task.standardOutput = output
            task.standardError = FileHandle.nullDevice
            do { try task.run() } catch { return false }
            let answer = output.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            return task.terminationStatus == 0
                && String(decoding: answer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "true"
        }
    }
}

import AppKit
import CoreAudio
import Foundation

/// Detects a likely call: a known call app (or a browser) is capturing microphone input.
///
/// Uses Core Audio's per-process objects (`kAudioHardwarePropertyProcessObjectList`,
/// `kAudioProcessPropertyIsRunningInput`), so Local Voice's own capture never counts and the end
/// of the call is visible even while Local Voice is recording. Reads only process bundle IDs and
/// an input-running flag; no audio, no window titles. Polled every few seconds by `AppModel`,
/// off the main thread (Core Audio property reads are thread-safe).
enum CallDetector {
    /// Bundle-ID prefixes of apps whose microphone use means "you are probably on a call".
    static let callApps: [(prefix: String, name: String)] = [
        ("us.zoom.", "Zoom"),
        ("com.microsoft.teams", "Microsoft Teams"),
        ("com.apple.FaceTime", "FaceTime"),
        ("com.cisco.webex", "Webex"),
        ("com.webex.", "Webex"),
        ("com.tinyspeck.slackmacgap", "Slack"),
        ("com.hnc.Discord", "Discord"),
        ("com.skype.", "Skype"),
        ("net.whatsapp.WhatsApp", "WhatsApp"),
        ("desktop.WhatsApp", "WhatsApp"),
        ("ru.keepcoder.Telegram", "Telegram"),
        ("org.whispersystems.signal-desktop", "Signal"),
        ("com.google.Chrome", "Google Chrome"),
        ("company.thebrowser.Browser", "Arc"),
        ("com.microsoft.edgemac", "Microsoft Edge"),
        ("com.brave.Browser", "Brave"),
        ("org.mozilla.firefox", "Firefox"),
    ]

    /// Name of the first call app currently capturing microphone input, or nil.
    static func activeCallApp() -> String? {
        let own = Bundle.main.bundleIdentifier
        for bundleID in inputProcessBundleIDs() where bundleID != own {
            if let match = callApps.first(where: { bundleID.hasPrefix($0.prefix) }) { return match.name }
        }
        return nil
    }

    /// Bundle IDs of every process with microphone input running.
    static func inputProcessBundleIDs() -> [String] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }

        var result: [String] = []
        for object in objects where isRunningInput(object) {
            if let bundleID = bundleID(of: object), !bundleID.isEmpty { result.append(bundleID) }
        }
        return result
    }

    private static func isRunningInput(_ object: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningInput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return false }
        return value != 0
    }

    private static func bundleID(of object: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

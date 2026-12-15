import Foundation

/// Menu features exposed by Hex's macOS Labs.
public struct DesktopLabs: Codable, Equatable, Sendable {
    public enum Feature: String, CaseIterable, Sendable {
        case dictate, pause, upcoming, recent, copyAudio, vocabulary, muteMeeting, hideMeetingTimer, hideMenuBarIcon
        case liveDictation, spokenStop, excludeDictation, annotate, localControl
        case speakerphone, referenceReduction, longDictation
    }

    private var enabled: Set<String> = []

    public init() {}

    public subscript(feature: Feature) -> Bool {
        get { enabled.contains(feature.rawValue) }
        set {
            if newValue { enabled.insert(feature.rawValue) }
            else { enabled.remove(feature.rawValue) }
        }
    }
}

public enum DictationHUDPosition: String, CaseIterable, Codable, Sendable {
    case top = "Top"
    case bottom = "Bottom"
    case off = "Off"
}

public enum RecordingAudioBehavior: String, CaseIterable, Codable, Sendable {
    case mute = "Mute"
    case pauseMedia = "Pause media"
    case lowerAudio = "Lower audio"
    case doNothing = "Do nothing"
}

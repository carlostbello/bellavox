import Foundation

public enum DictationCue: String, Sendable, Equatable {
    case start, stop, cancel, done, error, success
}

public enum DictationSoundSet: String, Codable, CaseIterable, Sendable {
    case classic, signature, click, soft, riseAndFall = "rise_and_fall", wood, analog, thock

    public enum Playback: Equatable, Sendable {
        case wav(set: DictationSoundSet, cue: DictationCue)
        case basso
        case silent
    }

    /// Hex feedback.rs `available`/`playing`: Rise and fall needs Labs › Rise and fall sounds,
    /// which BellaVox doesn't have, so the picker hides it and a saved choice plays Classic.
    public static var available: [DictationSoundSet] { allCases.filter { $0 != .riseAndFall } }
    public var playing: DictationSoundSet { self == .riseAndFall ? .classic : self }

    public var name: String {
        switch self {
        case .classic: "Classic keys"
        case .signature: "Kalimba"
        case .click: "Click"
        case .soft: "Soft tone"
        case .riseAndFall: "Rise and fall"
        case .wood: "Wood"
        case .analog: "Warm synth"
        case .thock: "Thock"
        }
    }

    public func playback(for cue: DictationCue) -> Playback {
        switch (self, cue) {
        case (.classic, .done), (.riseAndFall, .done), (.thock, .done): .silent
        case (.classic, .error), (.riseAndFall, .error): .basso
        case (.classic, .success), (.riseAndFall, .success): .wav(set: self, cue: .stop)
        case (.riseAndFall, .start): .wav(set: .soft, cue: .start)
        case (.riseAndFall, .cancel): .wav(set: .classic, cue: .cancel)
        default: .wav(set: self, cue: cue)
        }
    }

    /// A nonempty override disables output except for "0" and "false".
    public static func outputDisabled(_ value: String?) -> Bool {
        guard let value, !value.isEmpty else { return false }
        return value != "0" && value.lowercased() != "false"
    }
}

/// Queues playback without waiting on the output device. For a capture cue, the player reports
/// the interval that can reach the microphone, before handing the sound to the output device.
public protocol DictationFeedback: Sendable {
    func play(_ cue: DictationCue, job: JobID?)
    func playCaptureCue(_ cue: DictationCue, job: JobID, provisional: Bool,
                        willPlay: @escaping @Sendable (Range<HostTime>) -> Void)
    func retractStart(for job: JobID)
}

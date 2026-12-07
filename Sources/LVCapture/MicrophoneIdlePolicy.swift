enum MicrophoneIdlePolicy {
    enum Action: Equatable {
        case keepRecording, release, keepReady
    }

    static func action(isCapturing: Bool, releaseWhileIdle: Bool, authorized: Bool) -> Action {
        if isCapturing { return .keepRecording }
        if releaseWhileIdle || !authorized { return .release }
        return .keepReady
    }
}

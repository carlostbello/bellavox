import Foundation
import LVCore

/// Result of a short system-audio test from the setup assistant.
public enum SystemAudioProbeResult: Sendable, Equatable {
    /// The tap delivered non-silent audio: System Audio Recording works.
    case receivedAudio
    /// The tap ran but delivered only digital silence. Either nothing was playing, or System
    /// Audio Recording is denied (macOS then delivers zeros instead of an error).
    case silent
    /// The tap was created but delivered no audio blocks at all (often a pending or denied
    /// permission).
    case noAudioBlocks
    /// The tap could not be created.
    case failed(CaptureError)
}

/// Briefly starts and stops a system-audio process tap so macOS shows its System Audio Recording
/// prompt during setup instead of mid-call. Nothing is written to disk; samples are only
/// inspected for a peak level and dropped.
public enum SystemAudioPermissionProbe {
    /// Below this peak the probe counts audio as digital silence (≈ -100 dBFS).
    static let silenceFloor: Float = 1e-5

    public static func run(duration: Duration = .seconds(2)) async -> SystemAudioProbeResult {
        let tap = SystemAudioTap()
        let ring: StampedSampleRing
        do {
            ring = try tap.start()
        } catch let error as CaptureError {
            return .failed(error)
        } catch {
            return .failed(.tapCreationFailed(status: -1))
        }
        defer { tap.stop() }

        var blocks = 0
        var peak: Float = 0
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: duration)
        while clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            while let block = ring.popBlock() {
                blocks += 1
                for sample in block.samples { peak = max(peak, abs(sample)) }
            }
            if peak > silenceFloor { break }
        }
        LVLog.capture.info("system audio probe blocks=\(blocks, privacy: .public) audible=\(peak > silenceFloor, privacy: .public)")
        if peak > silenceFloor { return .receivedAudio }
        return blocks == 0 ? .noAudioBlocks : .silent
    }
}

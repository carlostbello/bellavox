import AVFAudio
import Foundation
import LVCore

struct MicrophoneTapLifecycle {
    private var installedFormat: (hardware: AVAudioFormat, output: AVAudioFormat)?
    var installed: Bool { installedFormat != nil }

    func canResume(hardware: AVAudioFormat, output: AVAudioFormat) -> Bool {
        installedFormat?.hardware == hardware && installedFormat?.output == output
    }

    mutating func activate(
        hardware: AVAudioFormat, output: AVAudioFormat, seconds: Double,
        install: (StampedSampleRing) throws -> Void,
        start: () throws -> Void, remove: () -> Void, stop: () -> Void
    ) throws -> StampedSampleRing {
        guard !installed else { throw CaptureError.engineStartFailed(status: -1) }
        guard hardware.channelCount > 0, hardware.sampleRate == output.sampleRate,
              StampedSampleRing.supports(rate: output.sampleRate, channels: Int(output.channelCount)),
              output.commonFormat == .pcmFormatFloat32 else {
            stop()
            throw CaptureError.noInputDevice
        }
        let ring = StampedSampleRing.sized(sampleRate: output.sampleRate, channels: Int(output.channelCount), seconds: seconds)
        do {
            try install(ring)
            installedFormat = (hardware, output)
            try start()
            return ring
        } catch {
            detach(remove)
            stop()
            throw CaptureError.engineStartFailed(status: Int32(truncatingIfNeeded: (error as NSError).code))
        }
    }

    mutating func detach(_ remove: () -> Void) {
        guard installed else { return }
        installedFormat = nil
        remove()
    }
}

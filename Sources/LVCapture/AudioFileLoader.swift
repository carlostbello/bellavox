import AVFAudio
import Foundation
import LVCore

/// Offline decode of a local audio file to canonical 16 kHz mono Float32 (for `lvtool` and
/// fixtures). Never used on a real-time path.
public enum AudioFileLoader {
    /// Reads `url` (any format `AVAudioFile` can open), downmixes explicitly, resamples to 16 kHz
    /// and flushes the converter tail. Non-finite samples become 0.
    public static func loadCanonical(_ url: URL) throws -> [Float] {
        try loadCanonical(url, downmix: .average)
    }

    public static func loadCanonical(_ url: URL, downmix: DownmixMode) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard format.sampleRate > 0, format.channelCount > 0 else { throw CaptureError.converterFailed }
        let resampler = try CanonicalResampler(inputSampleRate: format.sampleRate)
        let chunkFrames: AVAudioFrameCount = 65_536
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else {
            throw CaptureError.converterFailed
        }
        var output: [Float] = []
        let expected = Double(file.length) * CanonicalAudio.sampleRate / format.sampleRate
        if expected.isFinite, expected > 0 { output.reserveCapacity(Int(min(expected, 8_388_608))) }
        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: chunkFrames)
            if buffer.frameLength == 0 { break }
            output += try resampler.process(buffer: buffer, mode: downmix)
        }
        output += try resampler.flush()
        return output
    }
}

import AVFAudio
import Foundation
import LVCore

/// How multi-channel input becomes mono. Explicit so a 2-channel interface with a mic wired to
/// one input is not silently dropped or halved without a choice.
public enum DownmixMode: Sendable, Equatable {
    /// Mean of all channels (no clipping; a silent second channel costs 6 dB of level, not SNR).
    case average
    /// Use a single channel (clamped to the available range).
    case channel(Int)
}

/// Converts mono Float32 at the device rate to canonical 16 kHz mono Float32 with
/// `AVAudioConverter`. Not thread-safe; confine to one (non-real-time) queue.
///
/// Timing: `primeMethod = .normal` asks the converter to prime with zeros internally so output
/// sample 0 aligns with input sample 0 (zero added latency); the trailing frames held by the
/// filter are released by `flush()`. Callers therefore map output sample `k` to
/// `streamStart + k / 16 kHz`. (The alignment is asserted by `CanonicalResamplerTests` on the
/// runner; if it fails there, compensate with `converter.primeInfo` here.)
public final class CanonicalResampler {
    public let inputSampleRate: Double
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    /// nil when the input is already 16 kHz (pass-through).
    private let converter: AVAudioConverter?

    public init(inputSampleRate: Double) throws {
        guard StampedSampleRing.supports(rate: inputSampleRate, channels: 1),
              let inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputSampleRate, channels: 1, interleaved: false),
              let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: CanonicalAudio.sampleRate, channels: 1, interleaved: false)
        else { throw CaptureError.converterFailed }
        self.inputSampleRate = inputSampleRate
        self.inputFormat = inFormat
        self.outputFormat = outFormat
        if inputSampleRate == CanonicalAudio.sampleRate {
            converter = nil
        } else {
            guard let c = AVAudioConverter(from: inFormat, to: outFormat) else { throw CaptureError.converterFailed }
            c.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            c.primeMethod = .normal
            converter = c
        }
    }

    public var isPassThrough: Bool { converter == nil }

    /// Resamples one block of mono input. Returns whatever output the converter can produce now.
    public func process(_ mono: [Float]) throws -> [Float] {
        guard !mono.isEmpty else { return [] }
        guard let converter else { return Self.sanitized(mono) }
        guard let frameCount = AVAudioFrameCount(exactly: mono.count),
              let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: frameCount),
              let dst = input.floatChannelData?[0]
        else { throw CaptureError.converterFailed }
        mono.withUnsafeBufferPointer { src in
            if let base = src.baseAddress { dst.update(from: base, count: src.count) }
        }
        input.frameLength = frameCount
        return try run(converter, input: input, endOfStream: false)
    }

    /// Downmixes a PCM buffer of any channel count/layout (Float32 only), then resamples it.
    public func process(buffer: AVAudioPCMBuffer, mode: DownmixMode = .average) throws -> [Float] {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return [] }
        guard let data = buffer.floatChannelData else { throw CaptureError.converterFailed }
        let interleaved = buffer.format.isInterleaved
        var raw = [Float]()
        raw.reserveCapacity(frames * channels)
        if interleaved {
            raw.append(contentsOf: UnsafeBufferPointer(start: data[0], count: frames * channels))
        } else {
            for c in 0..<channels {
                raw.append(contentsOf: UnsafeBufferPointer(start: data[c], count: frames))
            }
        }
        let mono = Self.downmix(raw, channels: channels, frames: frames, interleaved: interleaved, mode: mode)
        return try process(mono)
    }

    /// Drains the converter's trailing frames (end of stream) and resets it for reuse.
    public func flush() throws -> [Float] {
        guard let converter else { return [] }
        defer { converter.reset() }
        return try run(converter, input: nil, endOfStream: true)
    }

    /// Discards internal state without producing output (e.g. after a cancelled stream).
    public func reset() {
        converter?.reset()
    }

    // MARK: - Downmix

    /// Explicit downmix to mono. `samples` holds `frames * channels` values, interleaved
    /// (frame-major) or channel-major. Non-finite samples become 0.
    public static func downmix(_ samples: [Float], channels: Int, frames: Int, interleaved: Bool, mode: DownmixMode) -> [Float] {
        let frames = min(frames, channels > 0 ? samples.count / channels : 0)
        guard channels > 0, frames > 0 else { return [] }
        if channels == 1 { return sanitized(Array(samples.prefix(frames))) }
        var out = [Float](repeating: 0, count: frames)
        samples.withUnsafeBufferPointer { src in
            func at(_ frame: Int, _ channel: Int) -> Float {
                let v = interleaved ? src[frame * channels + channel] : src[channel * frames + frame]
                return v.isFinite ? v : 0
            }
            switch mode {
            case .channel(let k):
                let ch = min(max(0, k), channels - 1)
                for f in 0..<frames { out[f] = at(f, ch) }
            case .average:
                let scale = 1 / Float(channels)
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels { sum += at(f, c) }
                    out[f] = sum * scale
                }
            }
        }
        return out
    }

    static func sanitized(_ samples: [Float]) -> [Float] {
        guard samples.contains(where: { !$0.isFinite }) else { return samples }
        return samples.map { $0.isFinite ? $0 : 0 }
    }

    // MARK: - Converter loop

    private func run(_ converter: AVAudioConverter, input: AVAudioPCMBuffer?, endOfStream: Bool) throws -> [Float] {
        let inFrames = Double(input?.frameLength ?? 0)
        let expected = Int((inFrames * CanonicalAudio.sampleRate / inputSampleRate).rounded(.up)) + 512
        guard let capacity = AVAudioFrameCount(exactly: expected),
              let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            throw CaptureError.converterFailed
        }
        let feeder = ConverterFeeder(buffer: input, endOfStream: endOfStream)
        var result: [Float] = []
        result.reserveCapacity(expected)
        // Bounded: each iteration either fills the output buffer or ends the call.
        for _ in 0..<10_000 {
            output.frameLength = 0
            // The NSError out-parameter is not needed: `.error` status alone fails the call.
            let status = converter.convert(to: output, error: nil) { _, inputStatus in
                feeder.provide(inputStatus)
            }
            if status == .error { throw CaptureError.converterFailed }
            let produced = Int(output.frameLength)
            if produced > 0, let p = output.floatChannelData?[0] {
                result.append(contentsOf: UnsafeBufferPointer(start: p, count: produced))
            }
            // .haveData: the output buffer was filled and more may be pending; anything else
            // (.inputRanDry, .endOfStream) means this call has produced all it can.
            if status != .haveData || produced == 0 { break }
        }
        return Self.sanitized(result)
    }
}

/// Hands the converter one buffer, then reports "no data now" (or end of stream).
/// A reference box so the input block captures no mutable local state.
private final class ConverterFeeder: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?
    private let endOfStream: Bool

    init(buffer: AVAudioPCMBuffer?, endOfStream: Bool) {
        self.buffer = buffer
        self.endOfStream = endOfStream
    }

    func provide(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        if let b = buffer {
            buffer = nil
            status.pointee = .haveData
            return b
        }
        status.pointee = endOfStream ? .endOfStream : .noDataNow
        return nil
    }
}

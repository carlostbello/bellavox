import AVFoundation
import CoreMedia
import Foundation
import LVCore
import os

/// Import failures. Associated values are file extensions only, never paths or content.
public enum MeetingImportError: Error, Sendable, Equatable {
    /// The extension is not one of `MeetingAudioImporter.supportedExtensions`.
    case unsupportedFormat(String)
    /// The container has no audio track (e.g. a silent screen recording).
    case noAudioTrack
    /// Neither AVFoundation reader could open the file.
    case unreadable
    /// Decoding failed part-way through.
    case decodeFailed
}

/// Offline import of a local audio or video file as a canonical meeting track (16 kHz mono
/// Float32). Never used on a real-time path; no network access (local file URLs only).
///
/// Decoding goes through `AVAssetReader` (WAV, AIFF, CAF, FLAC, MP3, AAC, M4A, MP4, MOV,
/// including the soundtrack of a video; several audio tracks are mixed), falling back to
/// `AVAudioFile` for audio files the asset reader cannot open. Decoded PCM is downmixed
/// explicitly and resampled by `CanonicalResampler`, so imported audio matches captured audio.
/// Cancellation is cooperative: `CancellationError` is thrown between decoded buffers.
public enum MeetingAudioImporter {
    public static let supportedExtensions: Set<String> = [
        "wav", "wave", "aif", "aiff", "aifc", "caf", "flac", "mp3", "aac", "adts",
        "m4a", "m4b", "mp4", "m4v", "mov",
    ]

    /// Summary of a decode (no content).
    public struct Info: Sendable, Equatable {
        /// Canonical samples produced.
        public let sampleCount: Int
        public let sourceSampleRate: Double
        public let sourceChannels: Int
        /// The container also carries video (the soundtrack was imported).
        public let containsVideo: Bool
        public var duration: Double { Double(sampleCount) / CanonicalAudio.sampleRate }
    }

    /// Default chunk handed to the sink: 10 s of canonical audio.
    public static let defaultChunkSamples = 10 * CanonicalAudio.sampleRateInt

    public static func isSupported(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    /// Decodes the whole file into memory.
    public static func decodeCanonical(_ url: URL, downmix: DownmixMode = .average) async throws -> [Float] {
        var output: [Float] = []
        _ = try await decode(url, downmix: downmix) { chunk, _ in
            output.append(contentsOf: chunk)
        }
        return output
    }

    /// Streams the decoded file into `writer` as chunks placed from `origin` (track sample `i`
    /// is at `origin + i / 16 kHz`). The caller closes the writer (e.g. a `CAFTrackWriter`).
    @discardableResult
    public static func importTrack(_ url: URL, into writer: any TrackWriting, origin: HostTime, downmix: DownmixMode = .average) async throws -> Info {
        try await decode(url, downmix: downmix) { chunk, offset in
            let start = origin.adding(seconds: Double(offset) / CanonicalAudio.sampleRate)
            try await writer.append(PCMChunk(samples: chunk, start: start))
        }
    }

    /// Decodes `url`, handing canonical chunks (≤ `chunkSamples`, in order) and their sample
    /// offset to `sink`.
    @discardableResult
    public static func decode(
        _ url: URL,
        downmix: DownmixMode = .average,
        chunkSamples: Int = defaultChunkSamples,
        sink: (_ samples: [Float], _ offset: Int) async throws -> Void
    ) async throws -> Info {
        try Task.checkCancellation()
        guard url.isFileURL else { throw MeetingImportError.unreadable }
        let ext = url.pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else { throw MeetingImportError.unsupportedFormat(ext) }
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw MeetingImportError.unreadable }

        let output = ChunkedOutput(chunkSamples: max(1, chunkSamples))
        do {
            let info = try await decodeWithAssetReader(url, downmix: downmix, output: output, sink: sink)
            LVLog.capture.info("meeting import decoded ext=\(ext, privacy: .public) samples=\(info.sampleCount, privacy: .public)")
            return info
        } catch let error as AssetReaderUnavailable {
            // Nothing has been emitted yet: retry with AVAudioFile (pure audio files only).
            guard output.emitted == 0 else { throw MeetingImportError.decodeFailed }
            do {
                let info = try await decodeWithAudioFile(url, downmix: downmix, output: output, sink: sink)
                LVLog.capture.info("meeting import decoded via audio file ext=\(ext, privacy: .public)")
                return info
            } catch is CancellationError {
                throw CancellationError()
            } catch let importError as MeetingImportError {
                throw importError
            } catch let fileError {
                throw (error.noAudio || fileError.noAudio) ? MeetingImportError.noAudioTrack : MeetingImportError.unreadable
            }
        }
    }

    // MARK: AVAssetReader

    /// The asset reader could not open the file (before any output). `noAudio` means the
    /// container opened but has no audio track.
    private struct AssetReaderUnavailable: Error {
        let noAudio: Bool
    }

    private static func decodeWithAssetReader(
        _ url: URL,
        downmix: DownmixMode,
        output: ChunkedOutput,
        sink: (_ samples: [Float], _ offset: Int) async throws -> Void
    ) async throws -> Info {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let audioTracks: [AVAssetTrack]
        let videoTracks: [AVAssetTrack]
        do {
            audioTracks = try await asset.loadTracks(withMediaType: .audio)
            videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        } catch {
            throw AssetReaderUnavailable(noAudio: false)
        }
        try Task.checkCancellation()
        guard !audioTracks.isEmpty else {
            if !videoTracks.isEmpty { throw MeetingImportError.noAudioTrack }
            throw AssetReaderUnavailable(noAudio: true)
        }

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw AssetReaderUnavailable(noAudio: false)
        }
        // Interleaved Float32 at the source rate and channel count; downmix + resampling are ours.
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let trackOutput: AVAssetReaderOutput
        if audioTracks.count == 1 {
            trackOutput = AVAssetReaderTrackOutput(track: audioTracks[0], outputSettings: settings)
        } else {
            trackOutput = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: settings)
        }
        trackOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(trackOutput) else { throw AssetReaderUnavailable(noAudio: false) }
        reader.add(trackOutput)
        guard reader.startReading() else { throw AssetReaderUnavailable(noAudio: false) }
        defer { if reader.status == .reading { reader.cancelReading() } }

        var resampler: CanonicalResampler?
        var sourceRate: Double = 0
        var sourceChannels = 0
        while true {
            try Task.checkCancellation()
            guard let sampleBuffer = trackOutput.copyNextSampleBuffer() else { break }
            guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  asbd.mSampleRate.isFinite, asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0
            else { continue }
            let channels = Int(asbd.mChannelsPerFrame)
            let interleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
            guard let raw = interleavedFloats(sampleBuffer), !raw.isEmpty else { continue }
            let frames = raw.count / channels
            guard frames > 0 else { continue }

            if resampler == nil || asbd.mSampleRate != sourceRate {
                if let previous = resampler { try await output.append(try previous.flush(), sink: sink) }
                resampler = try CanonicalResampler(inputSampleRate: asbd.mSampleRate)
                sourceRate = asbd.mSampleRate
            }
            sourceChannels = max(sourceChannels, channels)
            let mono = CanonicalResampler.downmix(raw, channels: channels, frames: frames, interleaved: interleaved, mode: downmix)
            guard let resampler else { continue }
            try await output.append(try resampler.process(mono), sink: sink)
        }
        switch reader.status {
        case .completed:
            break
        case .cancelled:
            throw CancellationError()
        default:
            if output.emitted == 0 && resampler == nil { throw AssetReaderUnavailable(noAudio: false) }
            throw MeetingImportError.decodeFailed
        }
        guard let resampler else { throw AssetReaderUnavailable(noAudio: true) }
        try await output.append(try resampler.flush(), sink: sink)
        try await output.finish(sink: sink)
        return Info(sampleCount: output.emitted, sourceSampleRate: sourceRate, sourceChannels: sourceChannels, containsVideo: !videoTracks.isEmpty)
    }

    /// Copies a sample buffer's PCM payload (Float32, interleaved as requested) into an array.
    private static func interleavedFloats(_ sampleBuffer: CMSampleBuffer) -> [Float]? {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        let count = length / MemoryLayout<Float>.size
        guard count > 0 else { return [] }
        var samples = [Float](repeating: 0, count: count)
        let status = samples.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size, destination: base)
        }
        return status == kCMBlockBufferNoErr ? samples : nil
    }

    // MARK: AVAudioFile fallback

    private static func decodeWithAudioFile(
        _ url: URL,
        downmix: DownmixMode,
        output: ChunkedOutput,
        sink: (_ samples: [Float], _ offset: Int) async throws -> Void
    ) async throws -> Info {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard format.sampleRate > 0, format.channelCount > 0 else { throw MeetingImportError.noAudioTrack }
        let resampler = try CanonicalResampler(inputSampleRate: format.sampleRate)
        let chunkFrames: AVAudioFrameCount = 65_536
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else {
            throw MeetingImportError.decodeFailed
        }
        while file.framePosition < file.length {
            try Task.checkCancellation()
            do {
                try file.read(into: buffer, frameCount: chunkFrames)
            } catch {
                throw MeetingImportError.decodeFailed
            }
            if buffer.frameLength == 0 { break }
            try await output.append(try resampler.process(buffer: buffer, mode: downmix), sink: sink)
        }
        try await output.append(try resampler.flush(), sink: sink)
        try await output.finish(sink: sink)
        return Info(sampleCount: output.emitted, sourceSampleRate: format.sampleRate, sourceChannels: Int(format.channelCount), containsVideo: false)
    }
}

/// Re-chunks decoder output into fixed-size sink calls with running sample offsets.
private final class ChunkedOutput {
    let chunkSamples: Int
    private var pending: [Float] = []
    /// Samples handed to the sink so far.
    private(set) var emitted = 0

    init(chunkSamples: Int) {
        self.chunkSamples = chunkSamples
        pending.reserveCapacity(chunkSamples)
    }

    func append(_ samples: [Float], sink: (_ samples: [Float], _ offset: Int) async throws -> Void) async throws {
        guard !samples.isEmpty else { return }
        pending.append(contentsOf: samples)
        while pending.count >= chunkSamples {
            let chunk = Array(pending.prefix(chunkSamples))
            pending.removeFirst(chunkSamples)
            try await sink(chunk, emitted)
            emitted += chunk.count
        }
    }

    func finish(sink: (_ samples: [Float], _ offset: Int) async throws -> Void) async throws {
        guard !pending.isEmpty else { return }
        let chunk = pending
        pending.removeAll()
        try await sink(chunk, emitted)
        emitted += chunk.count
    }
}

private extension Error {
    /// AVAudioFile reports a file without audio data as a format error.
    var noAudio: Bool {
        let ns = self as NSError
        return ns.domain == NSOSStatusErrorDomain && ns.code == Int(kAudioFileUnsupportedDataFormatError)
    }
}

import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import LVCore
import LVStorage
import Testing
@testable import LVCapture

/// Generates audio/video fixtures in a per-test temp directory.
struct ImportFixtures {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lv-import-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }

    func url(_ name: String) -> URL { directory.appendingPathComponent(name) }

    /// Per-channel tone generator: channel `c` gets `amplitudes[c] * sin(2π f t)`.
    static func tone(frames: Int, sampleRate: Double, frequency: Double, amplitude: Float) -> [Float] {
        (0..<frames).map { i in amplitude * Float(sin(2 * Double.pi * frequency * Double(i) / sampleRate)) }
    }

    /// Writes a file with `AVAudioFile` (type from the extension, encoding from `settings`).
    @discardableResult
    func writeAudioFile(_ name: String, settings: [String: Any], sampleRate: Double, channelAmplitudes: [Float], seconds: Double, frequency: Double = 440) throws -> URL {
        let url = url(name)
        let channels = AVAudioChannelCount(channelAmplitudes.count)
        var fileSettings = settings
        fileSettings[AVSampleRateKey] = sampleRate
        fileSettings[AVNumberOfChannelsKey] = Int(channels)
        let file = try AVAudioFile(forWriting: url, settings: fileSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = Int(seconds * sampleRate)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: channels, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        for (c, amplitude) in channelAmplitudes.enumerated() {
            let tone = Self.tone(frames: frames, sampleRate: sampleRate, frequency: frequency, amplitude: amplitude)
            tone.withUnsafeBufferPointer { buffer.floatChannelData![c].update(from: $0.baseAddress!, count: frames) }
        }
        try file.write(from: buffer)
        return url
    }

    static var wav16: [String: Any] { [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
    ] }
    static var aiff16: [String: Any] { [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: true, AVLinearPCMIsNonInterleaved: false,
    ] }
    static var float32: [String: Any] { [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
    ] }
    static var aac: [String: Any] { [AVFormatIDKey: kAudioFormatMPEG4AAC, AVEncoderBitRateKey: 128_000] }
    static var flac: [String: Any] { [AVFormatIDKey: kAudioFormatFLAC, AVEncoderBitDepthHintKey: 16] }

    /// Writes a QuickTime/MPEG-4 movie with `AVAssetWriter`: optional black H.264 video at 10 fps
    /// and/or an AAC mono 44.1 kHz soundtrack carrying a 440 Hz tone.
    func writeMovie(_ name: String, fileType: AVFileType, video: Bool, audio: Bool, seconds: Double, amplitude: Float = 0.5) async throws -> URL {
        let url = url(name)
        let writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        var videoInput: AVAssetWriterInput?
        var adaptor: AVAssetWriterInputPixelBufferAdaptor?
        if video {
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
            ])
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            videoInput = input
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64,
            ])
        }
        let rate = 44_100.0
        var audioInput: AVAssetWriterInput?
        if audio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000,
            ])
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            audioInput = input
        }
        guard writer.startWriting() else { throw writer.error ?? MeetingImportError.decodeFailed }
        writer.startSession(atSourceTime: .zero)

        let tone = Self.tone(frames: Int(seconds * rate), sampleRate: rate, frequency: 440, amplitude: amplitude)
        let step = 0.1
        var t = 0.0
        while t < seconds - 1e-9 {
            if let videoInput, let adaptor {
                try await Self.waitReady(videoInput)
                let frame = try Self.blackFrame(pool: adaptor.pixelBufferPool)
                guard adaptor.append(frame, withPresentationTime: CMTime(seconds: t, preferredTimescale: 600)) else {
                    throw writer.error ?? MeetingImportError.decodeFailed
                }
            }
            if let audioInput {
                try await Self.waitReady(audioInput)
                let first = Int(t * rate)
                let last = min(tone.count, Int((t + step) * rate))
                let buffer = try Self.audioSampleBuffer(Array(tone[first..<last]), sampleRate: rate, startFrame: first)
                guard audioInput.append(buffer) else { throw writer.error ?? MeetingImportError.decodeFailed }
            }
            t += step
        }
        videoInput?.markAsFinished()
        audioInput?.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? MeetingImportError.decodeFailed }
        return url
    }

    private static func waitReady(_ input: AVAssetWriterInput) async throws {
        var spins = 0
        while !input.isReadyForMoreMediaData {
            spins += 1
            if spins > 2_000 { throw MeetingImportError.decodeFailed }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private static func blackFrame(pool: CVPixelBufferPool?) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        if let pool {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        } else {
            CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
        }
        guard let buffer else { throw MeetingImportError.decodeFailed }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            memset(base, 0, CVPixelBufferGetDataSize(buffer))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    /// Mono Float32 LPCM sample buffer for `AVAssetWriterInput`.
    private static func audioSampleBuffer(_ samples: [Float], sampleRate: Double, startFrame: Int) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0
        )
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                             magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format) == noErr,
              let format
        else { throw MeetingImportError.decodeFailed }
        let byteCount = samples.count * 4
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: byteCount, flags: 0, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block
        else { throw MeetingImportError.decodeFailed }
        let status = samples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount)
        }
        guard status == kCMBlockBufferNoErr else { throw MeetingImportError.decodeFailed }
        var sampleBuffer: CMSampleBuffer?
        let pts = CMTime(value: CMTimeValue(startFrame), timescale: CMTimeScale(sampleRate))
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                                                   sampleCount: samples.count, presentationTimeStamp: pts,
                                                                   packetDescriptions: nil, sampleBufferOut: &sampleBuffer) == noErr,
              let sampleBuffer
        else { throw MeetingImportError.decodeFailed }
        return sampleBuffer
    }
}

enum ImportChecks {
    static func rms(_ x: ArraySlice<Float>) -> Float {
        guard !x.isEmpty else { return 0 }
        return (x.reduce(Float(0)) { $0 + $1 * $1 } / Float(x.count)).squareRoot()
    }

    /// Dominant frequency estimated from rising zero crossings over the middle of the signal.
    static func frequency(_ x: [Float], sampleRate: Double = 16_000) -> Double {
        let lower = x.count / 4, upper = 3 * x.count / 4
        guard upper > lower + 1 else { return 0 }
        var crossings = 0
        for i in (lower + 1)..<upper where x[i - 1] < 0 && x[i] >= 0 { crossings += 1 }
        return Double(crossings) / (Double(upper - lower) / sampleRate)
    }

    static func middle(_ x: [Float]) -> ArraySlice<Float> {
        x[(x.count / 4)..<(3 * x.count / 4)]
    }
}

@Suite struct MeetingAudioImporterTests {
    @Test func supportedExtensions() {
        for ext in ["wav", "WAV", "aiff", "aif", "caf", "flac", "mp3", "aac", "m4a", "mp4", "mov"] {
            #expect(MeetingAudioImporter.isSupported(URL(fileURLWithPath: "/tmp/x.\(ext)")))
        }
        #expect(!MeetingAudioImporter.isSupported(URL(fileURLWithPath: "/tmp/x.txt")))
        #expect(!MeetingAudioImporter.isSupported(URL(fileURLWithPath: "/tmp/noext")))
    }

    @Test func decodesStereoWAVToCanonical() async throws {
        let fx = try ImportFixtures()
        defer { fx.cleanup() }
        let url = try fx.writeAudioFile("tone.wav", settings: ImportFixtures.wav16, sampleRate: 44_100, channelAmplitudes: [0.5, 0.5], seconds: 1.5)
        var info: MeetingAudioImporter.Info?
        var samples: [Float] = []
        info = try await MeetingAudioImporter.decode(url) { chunk, offset in
            #expect(offset == samples.count)
            samples += chunk
        }
        #expect(abs(samples.count - 24_000) <= 16)
        #expect(info?.sampleCount == samples.count)
        #expect(info?.sourceSampleRate == 44_100)
        #expect(info?.sourceChannels == 2)
        #expect(info?.containsVideo == false)
        #expect(abs(ImportChecks.rms(ImportChecks.middle(samples)) - 0.3536) < 0.01)
        #expect(abs(ImportChecks.frequency(samples) - 440) < 5)
    }

    @Test func downmixModesAreExplicit() async throws {
        let fx = try ImportFixtures()
        defer { fx.cleanup() }
        // Left: tone; right: silence.
        let url = try fx.writeAudioFile("left.wav", settings: ImportFixtures.wav16, sampleRate: 48_000, channelAmplitudes: [0.5, 0], seconds: 1)
        let average = try await MeetingAudioImporter.decodeCanonical(url)
        let left = try await MeetingAudioImporter.decodeCanonical(url, downmix: .channel(0))
        let right = try await MeetingAudioImporter.decodeCanonical(url, downmix: .channel(1))
        #expect(abs(ImportChecks.rms(ImportChecks.middle(average)) - 0.1768) < 0.01)
        #expect(abs(ImportChecks.rms(ImportChecks.middle(left)) - 0.3536) < 0.01)
        #expect(ImportChecks.rms(ImportChecks.middle(right)) < 1e-3)
    }

    @Test(arguments: [
        ("tone.aiff", 48_000.0, "aiff"),
        ("tone.caf", 22_050.0, "caf"),
        ("tone16k.wav", 16_000.0, "wav"),
    ])
    func decodesPCMContainers(name: String, rate: Double, kind: String) async throws {
        let fx = try ImportFixtures()
        defer { fx.cleanup() }
        let settings = kind == "aiff" ? ImportFixtures.aiff16 : (kind == "caf" ? ImportFixtures.float32 : ImportFixtures.wav16)
        let url = try fx.writeAudioFile(name, settings: settings, sampleRate: rate, channelAmplitudes: [0.4], seconds: 1)
        let samples = try await MeetingAudioImporter.decodeCanonical(url)
        #expect(abs(samples.count - 16_000) <= 16)
        #expect(abs(ImportChecks.rms(ImportChecks.middle(samples)) - 0.2828) < 0.01)
        #expect(abs(ImportChecks.frequency(samples) - 440) < 5)
    }

    @Test func decodesFLAC() async throws {
        let fx = try ImportFixtures()
        defer { fx.cleanup() }
        let url = try fx.writeAudioFile("tone.flac", settings: ImportFixtures.flac, sampleRate: 48_000, channelAmplitudes: [0.5], seconds: 1)
        let samples = try await MeetingAudioImporter.decodeCanonical(url)
        #expect(abs(samples.count - 16_000) <= 16)
        #expect(abs(ImportChecks.rms(ImportChecks.middle(samples)) - 0.3536) < 0.01)
    }

    @Test func decodesAACInM4A() async throws {
        let fx = try ImportFixtures()
        defer { fx.cleanup() }
        let url = try fx.writeAudioFile("tone.m4a", settings: ImportFixtures.aac, sampleRate: 44_100, channelAmplitudes: [0.5, 0.5], seconds: 2)
        let samples = try await MeetingAudioImporter.decodeCanonical(url)
        // AAC priming/padding may add or trim up to a few frames of 1024 samples.
        #expect(abs(samples.count - 32_000) <= 2_048)
        #expect(abs(ImportChecks.rms(ImportChecks.middle(samples)) - 0.3536) < 0.03)
        #expect(abs(ImportChecks.frequency(samples) - 440) < 5)
    }

    @Test func decodesAudioOnlyMP4() async throws {
        let fx = try ImportFixtures()
        defer { fx.cleanup() }
        let url = try await fx.writeMovie("audio.mp4", fileType: .mp4, video: false, audio: true, seconds: 1.5)
        let samples = try await MeetingAudioImporter.decodeCanonical(url)
        #expect(abs(samples.count - 24_000) <= 2_048)
        #expect(abs(ImportChecks.rms(ImportChecks.middle(samples)) - 0.3536) < 0.03)
    }

    @Test func importsTheSoundtrackOfAVideo() async throws {
        let fx = try ImportFixtures()
        defer { fx.cleanup() }
        let url = try await fx.writeMovie("call.mov", fileType: .mov, video: true, audio: true, seconds: 1.5)
        var samples: [Float] = []
        let info = try await MeetingAudioImporter.decode(url) { chunk, _ in samples += chunk }
        #expect(info.containsVideo)
        #expect(info.sourceChannels == 1)
        #expect(abs(samples.count - 24_000) <= 2_048)
        #expect(abs(ImportChecks.rms(ImportChecks.middle(samples)) - 0.3536) < 0.03)
        #expect(abs(ImportChecks.frequency(samples) - 440) < 5)
    }

    @Test func videoWithoutSoundtrackIsRejected() async throws {
        let fx = try ImportFixtures()
        defer { fx.cleanup() }
        let url = try await fx.writeMovie("silent.mov", fileType: .mov, video: true, audio: false, seconds: 0.5)
        await #expect(throws: MeetingImportError.noAudioTrack) {
            _ = try await MeetingAudioImporter.decodeCanonical(url)
        }
    }

    @Test func importsIntoACAFTrackWriter() async throws {
        let fx = try ImportFixtures()
        defer { fx.cleanup() }
        let source = try fx.writeAudioFile("meeting.m4a", settings: ImportFixtures.aac, sampleRate: 48_000, channelAmplitudes: [0.5], seconds: 2.5)
        let origin = HostTime(nanos: 5_000_000_000)
        let trackURL = fx.url("tracks/microphone.caf")
        let writer = try CAFTrackWriter(url: trackURL, source: .microphone, origin: origin)
        let info = try await MeetingAudioImporter.importTrack(source, into: writer, origin: origin)
        let summary = try await writer.close()
        #expect(summary.sampleCount == Int64(info.sampleCount))
        let decoded = try CAFFormat.decode(Data(contentsOf: trackURL))
        #expect(decoded.count == info.sampleCount)
        #expect(abs(ImportChecks.rms(ImportChecks.middle(decoded)) - 0.3536) < 0.03)
    }

    @Test func chunksAreBoundedAndContiguous() async throws {
        let fx = try ImportFixtures()
        defer { fx.cleanup() }
        let url = try fx.writeAudioFile("chunks.wav", settings: ImportFixtures.wav16, sampleRate: 16_000, channelAmplitudes: [0.3], seconds: 1)
        var offsets: [Int] = []
        var sizes: [Int] = []
        let info = try await MeetingAudioImporter.decode(url, chunkSamples: 4_000) { chunk, offset in
            offsets.append(offset)
            sizes.append(chunk.count)
        }
        #expect(sizes.allSatisfy { $0 <= 4_000 && $0 > 0 })
        #expect(offsets == sizes.indices.map { sizes[..<$0].reduce(0, +) })
        #expect(sizes.reduce(0, +) == info.sampleCount)
    }

    @Test func rejectsUnsupportedMissingAndCorruptFiles() async throws {
        let fx = try ImportFixtures()
        defer { fx.cleanup() }
        let text = fx.url("notes.txt")
        try Data("hello".utf8).write(to: text)
        await #expect(throws: MeetingImportError.unsupportedFormat("txt")) {
            _ = try await MeetingAudioImporter.decodeCanonical(text)
        }
        await #expect(throws: MeetingImportError.unreadable) {
            _ = try await MeetingAudioImporter.decodeCanonical(fx.url("missing.wav"))
        }
        let garbage = fx.url("garbage.wav")
        try Data((0..<4_096).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: garbage)
        await #expect(throws: MeetingImportError.self) {
            _ = try await MeetingAudioImporter.decodeCanonical(garbage)
        }
    }

    @Test func cancellationStopsDecoding() async throws {
        let fx = try ImportFixtures()
        defer { fx.cleanup() }
        let url = try fx.writeAudioFile("long.wav", settings: ImportFixtures.wav16, sampleRate: 48_000, channelAmplitudes: [0.2], seconds: 60)
        let task = Task { try await MeetingAudioImporter.decodeCanonical(url) }
        task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }
}

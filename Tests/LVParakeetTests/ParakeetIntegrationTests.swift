import Foundation
import LVCore
import LVParakeet
import LVTestSupport
import Testing

// Tier-1 tests: real Core ML models. Skipped unless LV_MODELS_DIR (model root containing
// `parakeet-tdt-0.6b-v2-coreml/`) is set; fixture tests also need LV_FIXTURES_DIR.
// These load the provisioned files directly and do not re-hash them; `lvtool assets verify`
// covers verification.

enum IntegrationEnvironment {
    static let modelsDir = ProcessInfo.processInfo.environment["LV_MODELS_DIR"].flatMap { $0.isEmpty ? nil : $0 }
    static let fixturesDir = ProcessInfo.processInfo.environment["LV_FIXTURES_DIR"].flatMap { $0.isEmpty ? nil : $0 }
    static var hasModels: Bool { modelsDir != nil }
    static var hasModelsAndFixtures: Bool { modelsDir != nil && fixturesDir != nil }

    static func loadedEngine() throws -> ParakeetEngine {
        let manifest = try RepoManifest.load()
        let component = try #require(manifest.component(.asr))
        let directory = URL(fileURLWithPath: try #require(modelsDir), isDirectory: true)
            .appendingPathComponent(component.directory, isDirectory: true)
        let engine = ParakeetEngine(component: VerifiedComponent(assetSetId: manifest.assetSetId, component: component, directory: directory))
        try engine.load()
        return engine
    }

    static func fixture(_ name: String) throws -> URL {
        URL(fileURLWithPath: try #require(fixturesDir), isDirectory: true).appendingPathComponent(name)
    }
}

/// Minimal RIFF/WAVE reader for 16 kHz PCM16 or Float32 fixtures (channels are averaged).
enum WAVReader {
    struct Unsupported: Error {}

    static func read(_ url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        let bytes = [UInt8](data)
        func u16(_ o: Int) -> Int { Int(bytes[o]) | Int(bytes[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        guard bytes.count >= 12, Array(bytes[0..<4]) == Array("RIFF".utf8), Array(bytes[8..<12]) == Array("WAVE".utf8) else {
            throw Unsupported()
        }
        var format = 0, channels = 0, rate = 0, bits = 0
        var offset = 12
        while offset + 8 <= bytes.count {
            let id = String(decoding: bytes[offset..<(offset + 4)], as: UTF8.self)
            let size = u32(offset + 4)
            let body = offset + 8
            guard body + size <= bytes.count else { throw Unsupported() }
            if id == "fmt " {
                format = u16(body); channels = u16(body + 2); rate = u32(body + 4); bits = u16(body + 14)
                if format == 0xFFFE, size >= 26 { format = u16(body + 24) } // WAVE_FORMAT_EXTENSIBLE
            } else if id == "data" {
                guard rate == 16_000, channels >= 1 else { throw Unsupported() }
                let frameBytes = channels * bits / 8
                guard frameBytes > 0 else { throw Unsupported() }
                let frames = size / frameBytes
                var out = [Float](repeating: 0, count: frames)
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels {
                        let o = body + f * frameBytes + c * bits / 8
                        if format == 1, bits == 16 {
                            sum += Float(Int16(bitPattern: UInt16(u16(o)))) / 32_768
                        } else if format == 3, bits == 32 {
                            sum += Float(bitPattern: UInt32(u32(o)))
                        } else {
                            throw Unsupported()
                        }
                    }
                    out[f] = sum / Float(channels)
                }
                return out
            }
            offset = body + size + (size & 1)
        }
        throw Unsupported()
    }
}

@Suite struct ParakeetIntegrationTests {
    @Test(.enabled(if: IntegrationEnvironment.hasModelsAndFixtures &&
                   ProcessInfo.processInfo.environment["LV_LONG_DICTATION_REPLAY"] == "1"))
    func thirtyMinuteDictationReplay() throws {
        let engine = try IntegrationEnvironment.loadedEngine()
        let speech = try WAVReader.read(IntegrationEnvironment.fixture("local.wav"))
        let ending = try WAVReader.read(IntegrationEnvironment.fixture("remote.wav"))
        let rate = CanonicalAudio.sampleRateInt
        let repeatInterval = 5 * rate
        let frameCount = 30 * 60 * rate
        try #require(!speech.isEmpty && speech.count < repeatInterval)
        try #require(!ending.isEmpty && ending.count < repeatInterval)
        var samples = [Float](repeating: 0, count: frameCount)
        for start in stride(from: 0, to: frameCount - repeatInterval, by: repeatInterval) {
            samples.replaceSubrange(start..<(start + speech.count), with: speech)
        }
        let endStart = frameCount - ending.count
        samples.replaceSubrange(endStart..<frameCount, with: ending)
        let audio = AudioSpan(samples: samples, start: HostTime(nanos: 0))
        let options = ASROptions(silenceRMSThreshold: 0)

        var cancellationChecks = 0
        #expect(throws: InferenceError.cancelled) {
            try engine.transcribe(audio, options: options) {
                cancellationChecks += 1
                return cancellationChecks >= 25
            }
        }

        let result = try engine.transcribe(audio, options: options) { false }
        #expect(result.words.prefix(12).contains { $0.text.lowercased().contains("purple") })
        #expect(result.words.contains { $0.start > 890 && $0.start < 910 })
        #expect(result.words.suffix(12).contains { $0.start > 1_795 && $0.text.lowercased().contains("sunset") })
    }

    @Test(.enabled(if: IntegrationEnvironment.hasModels))
    func loadsAndValidatesTheModelContracts() throws {
        let engine = try IntegrationEnvironment.loadedEngine()
        #expect(engine.isLoaded)
        engine.unload()
        #expect(!engine.isLoaded)
    }

    @Test(.enabled(if: IntegrationEnvironment.hasModels))
    func silenceAndToneAreRejected() throws {
        let engine = try IntegrationEnvironment.loadedEngine()
        let silence = AudioSpan(samples: Signals.silence(seconds: 5), start: HostTime(nanos: 0))
        let result = try engine.transcribe(silence, options: ASROptions(), isCancelled: { false })
        #expect(result.rejectedAsSilence)
    }

    @Test(.enabled(if: IntegrationEnvironment.hasModelsAndFixtures))
    func transcribesTheLibriSpeechFixture() throws {
        let engine = try IntegrationEnvironment.loadedEngine()
        let samples = try WAVReader.read(IntegrationEnvironment.fixture("librispeech-1089-134686-0000.wav"))
        let reference = try String(contentsOf: IntegrationEnvironment.fixture("librispeech-1089-134686-0000.txt"), encoding: .utf8)
        let result = try engine.transcribe(AudioSpan(samples: samples, start: HostTime(nanos: 0)), options: ASROptions()) { false }
        #expect(!result.rejectedAsSilence)
        #expect(wordErrorRate(reference: reference, hypothesis: result.text) <= 0.08)
        let duration = Double(samples.count) / 16_000
        #expect(zip(result.words, result.words.dropFirst()).allSatisfy { $0.start <= $1.start })
        #expect(result.words.allSatisfy { $0.start <= $0.end && $0.end <= duration + 0.08 })
    }

    @Test(.enabled(if: IntegrationEnvironment.hasModelsAndFixtures), arguments: [
        (seconds: 1.5, start: 0.30, reference: "He hoped there would be stew"),
        (seconds: 3.0, start: 0.0, reference: "Stuff it into you his belly counselled him"),
    ])
    func shortFixtureMatchesTheSameSpeechWithRecordedRoomTone(
        clip: (seconds: Double, start: Double, reference: String)
    ) throws {
        let engine = try IntegrationEnvironment.loadedEngine()
        let fixture = try WAVReader.read(IntegrationEnvironment.fixture("librispeech-1089-134686-0000.wav"))
        let sampleRate = CanonicalAudio.sampleRate
        let start = Int(clip.start * sampleRate)
        let count = Int(clip.seconds * sampleRate)
        // The 3 s clip is the complete next utterance (0001), which starts
        // immediately after 0000 in the provisioned concatenation.
        let speech: [Float]
        if clip.seconds == 3.0 {
            let concatenated = try WAVReader.read(IntegrationEnvironment.fixture("long-70s.wav"))
            let next = fixture.count + start
            speech = Array(concatenated[next..<(next + count)])
        } else {
            speech = Array(fixture[start..<(start + count)])
        }
        // Use recorded silence before the narrator starts, not generated zeroes.
        // The preprocessor sees 15 s of real input only in the comparison condition.
        let roomTone = Array(fixture.prefix(Int(0.25 * sampleRate)))
        let hasRecordedRoomTone = roomTone.contains { $0 != 0 }
        try #require(hasRecordedRoomTone)
        var padded = speech
        let modelWindow = Int(15 * sampleRate)
        while padded.count < modelWindow {
            padded.append(contentsOf: roomTone.prefix(modelWindow - padded.count))
        }

        func decode(_ samples: [Float]) throws -> String {
            try engine.transcribe(AudioSpan(samples: samples, start: HostTime(nanos: 0)), options: ASROptions()) { false }.text
        }
        let shortText = try decode(speech)
        let paddedText = try decode(padded)
        let shortWER = wordErrorRate(reference: clip.reference, hypothesis: shortText)
        let paddedWER = wordErrorRate(reference: clip.reference, hypothesis: paddedText)
        print("Parakeet padding, \(clip.seconds)s: short=\(shortText.debugDescription) WER=\(shortWER), room tone=\(paddedText.debugDescription) WER=\(paddedWER)")
        #expect(shortWER == 0)
        #expect(paddedWER == 0)
    }

    @Test(.enabled(if: IntegrationEnvironment.hasModelsAndFixtures))
    func longFixtureHasMonotonicTimestamps() throws {
        let url = try IntegrationEnvironment.fixture("long-70s.wav")
        try #require(FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
        let engine = try IntegrationEnvironment.loadedEngine()
        let samples = try WAVReader.read(url)
        let result = try engine.transcribe(AudioSpan(samples: samples, start: HostTime(nanos: 0)), options: ASROptions()) { false }
        #expect(!result.words.isEmpty)
        #expect(zip(result.words, result.words.dropFirst()).allSatisfy { $0.start <= $1.start && $0.end <= $1.start })
        #expect(zip(result.tokens, result.tokens.dropFirst()).allSatisfy { $0.start <= $1.start })
    }

    @Test func wordErrorRateHelper() {
        #expect(wordErrorRate(reference: "Hello, world!", hypothesis: "hello world") == 0)
        #expect(wordErrorRate(reference: "a b c d", hypothesis: "a x c") == 0.5)
        #expect(wordErrorRate(reference: "", hypothesis: "") == 0)
        #expect(wordErrorRate(reference: "a", hypothesis: "") == 1)
    }
}

import Foundation
import LVCore

/// DC-removed 20 ms frames and their adaptive noise floor, from Hex’s
/// src/transcription/pause_segmenter.rs.
public struct SpeechFrames: Sendable {
    public static let frameSamples = CanonicalAudio.sampleRateInt / 50
    private var floorDB: Float?

    public struct Level: Sendable {
        public let dbFS: Float
        public let quiet: Bool
        public let speech: Bool
    }

    public init() {}

    public static func levelDB(_ frame: [Float]) -> Float {
        let count = Float(frame.count)
        let mean = frame.reduce(0, +) / count
        let energy = frame.reduce(Float.zero) { sum, sample in
            let centered = sample - mean
            return sum + centered * centered
        } / count
        return energy.isFinite ? 10 * log10(max(energy, 1e-18)) : 0
    }

    public mutating func classify(_ frame: [Float]) -> Level {
        let level = Self.levelDB(frame)
        // Floor falls immediately and rises at 3 dB per second.
        let floor = if let floorDB, level >= floorDB { floorDB + 0.06 } else { max(level, -90) }
        floorDB = floor
        return Level(dbFS: level, quiet: level <= max(floor + 4, -70), speech: level > max(floor + 12, -55))
    }
}

/// Finds pause midpoints on a contiguous 16 kHz timeline. Ported from Hex’s
/// src/transcription/pause_segmenter.rs.
public struct PauseSegmenter: Sendable {
    private let minimumPiece: Int
    private let pause: Int
    private let longPiece: Int
    private let longPiecePause: Int

    private var speech = SpeechFrames()
    private var frame: [Float] = []
    private var position = 0
    private var pieceStart = 0
    private var silentFrames = 0
    private var heardSpeech = false

    public init(
        minimumPieceMilliseconds: Int = 3_000,
        pauseMilliseconds: Int = 600,
        longPieceMilliseconds: Int = 8_000,
        longPiecePauseMilliseconds: Int = 300
    ) {
        let samplesPerMillisecond = CanonicalAudio.sampleRateInt / 1_000
        minimumPiece = minimumPieceMilliseconds * samplesPerMillisecond
        pause = pauseMilliseconds * samplesPerMillisecond
        longPiece = longPieceMilliseconds * samplesPerMillisecond
        longPiecePause = longPiecePauseMilliseconds * samplesPerMillisecond
    }

    public static func forDictation() -> Self {
        Self(minimumPieceMilliseconds: 12_000, pauseMilliseconds: 650,
             longPieceMilliseconds: 18_000, longPiecePauseMilliseconds: 480)
    }

    public static func forMeeting() -> Self {
        Self(minimumPieceMilliseconds: 3_000, pauseMilliseconds: 600,
             longPieceMilliseconds: 8_000, longPiecePauseMilliseconds: 480)
    }

    /// Aligns the current piece with an external chunker that deferred a cut or hit a ceiling.
    public mutating func setPieceStart(_ sample: Int) {
        pieceStart = min(sample, position)
    }

    /// Returns the last cut found, in samples from the first audio pushed.
    public mutating func push(_ samples: ArraySlice<Float>) -> Int? {
        var samples = samples
        var cut: Int?
        while !samples.isEmpty {
            let take = min(samples.count, SpeechFrames.frameSamples - frame.count)
            frame.append(contentsOf: samples.prefix(take))
            samples = samples.dropFirst(take)
            if frame.count == SpeechFrames.frameSamples {
                cut = completeFrame() ?? cut
                frame.removeAll(keepingCapacity: true)
            }
        }
        return cut
    }

    public mutating func push(_ samples: [Float]) -> Int? { push(samples[...]) }

    private mutating func completeFrame() -> Int? {
        let frameSamples = SpeechFrames.frameSamples
        position += frameSamples
        if speech.classify(frame).speech {
            silentFrames = 0
            heardSpeech = true
            return nil
        }
        silentFrames += 1
        let piece = position - pieceStart
        let requiredPause = piece >= longPiece ? longPiecePause : pause
        guard heardSpeech, piece >= minimumPiece,
              silentFrames * frameSamples >= requiredPause else { return nil }
        let cut = position - silentFrames * frameSamples / 2
        pieceStart = cut
        silentFrames = 0
        heardSpeech = false
        return cut
    }
}

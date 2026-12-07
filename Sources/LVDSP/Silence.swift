import Accelerate
import Foundation

/// Whole-span energy gate applied before any ASR model call (Astra: "treat silence as no text").
public enum SilenceGate {
    /// Root-mean-square of `samples` (linear). Returns 0 for an empty buffer.
    public static func rms(_ samples: [Float]) -> Float {
        samples.withUnsafeBufferPointer { rms($0) }
    }

    /// Root-mean-square of a contiguous slice (linear). Returns 0 for an empty slice.
    public static func rms(_ samples: ArraySlice<Float>) -> Float {
        samples.withUnsafeBufferPointer { rms($0) }
    }

    /// Root-mean-square of a buffer (linear). Returns 0 for an empty buffer.
    public static func rms(_ buffer: UnsafeBufferPointer<Float>) -> Float {
        guard let base = buffer.baseAddress, buffer.count > 0 else { return 0 }
        var result: Float = 0
        vDSP_rmsqv(base, 1, &result, vDSP_Length(buffer.count))
        return result
    }

    /// True when the span carries no usable signal: empty, RMS below `threshold`, or a
    /// non-finite RMS (NaN/inf input is never forwarded to a model as if it were speech).
    public static func isSilent(_ samples: [Float], threshold: Float) -> Bool {
        if samples.isEmpty { return true }
        let value = rms(samples)
        guard value.isFinite else { return true }
        return value < threshold
    }
}

/// Finds low-energy points, e.g. to place a cut inside a pause.
public enum PauseFinder {
    /// Sample index (absolute, inside `samples`) at the centre of the analysis window with the
    /// lowest short-term energy within `range`. Windows of `windowSamples` are evaluated every
    /// `hopSamples`; ties resolve to the earliest window. If `range` (clamped to the buffer) is
    /// shorter than one window, its midpoint is returned. An empty buffer returns
    /// `range.lowerBound` clamped to 0.
    public static func quietestPoint(in samples: [Float], range: Range<Int>, windowSamples: Int, hopSamples: Int = 160) -> Int {
        let lower = min(max(0, range.lowerBound), samples.count)
        let upper = min(max(lower, range.upperBound), samples.count)
        let window = max(1, windowSamples)
        let hop = max(1, hopSamples)
        guard upper > lower else { return lower }
        guard upper - lower >= window else { return lower + (upper - lower) / 2 }

        var bestStart = lower
        var bestEnergy = Float.infinity
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var start = lower
            while start + window <= upper {
                var energy: Float = 0
                vDSP_svesq(base + start, 1, &energy, vDSP_Length(window))
                if energy < bestEnergy {
                    bestEnergy = energy
                    bestStart = start
                }
                start += hop
            }
        }
        return bestStart + window / 2
    }
}

/// Dictation level gate from Hex’s src/dictation.rs. Measures the actual recording before
/// model padding, using DC-removed 30 ms windows and a relative noise floor.
public struct LevelGate: Sendable {
    public static let windowSamples = 480
    private static let levelFloor: Float = -120
    public let loudestDBFS: Float
    public let noiseFloorDBFS: Float?
    public let sustainedWindows: Int

    public var passes: Bool { loudestDBFS >= -50 || sustainedWindows >= 6 }

    public init(_ samples: [Float]) {
        let levels = stride(from: 0, to: samples.count, by: Self.windowSamples).map { start -> Float in
            let window = samples[start..<min(start + Self.windowSamples, samples.count)]
            let count = Double(window.count)
            let mean = window.reduce(0) { $0 + Double($1) } / count
            let variance = window.reduce(0) { sum, sample in
                let centered = Double(sample) - mean
                return sum + centered * centered
            } / count
            guard variance.isFinite else { return Self.levelFloor }
            return Float(20 * log10(max(1e-6, variance.squareRoot())))
        }
        loudestDBFS = levels.max() ?? Self.levelFloor
        let audible = levels.filter { $0 > Self.levelFloor }.sorted()
        noiseFloorDBFS = audible.isEmpty ? nil : audible[(audible.count - 1) / 10]
        sustainedWindows = noiseFloorDBFS.map { Self.longestRun(levels, threshold: max($0 + 12, -66)) } ?? 0
    }

    private static func longestRun(_ levels: [Float], threshold: Float) -> Int {
        var run = 0
        var longest = 0
        var bridged = false
        for level in levels {
            if level >= threshold {
                run += 1
                longest = max(run, longest)
                bridged = false
            } else if run == 0 || bridged {
                run = 0
                bridged = false
            } else {
                bridged = true
            }
        }
        return longest
    }
}

/// The app has no Silero model. Use the same local frame detector as its
/// pause planner, treating steady loud audio as potentially spoken.
public enum QuietPieceAudio {
    public static func heardNothing(_ samples: ArraySlice<Float>) -> Bool {
        var frames = SpeechFrames()
        let size = SpeechFrames.frameSamples
        for start in stride(from: samples.startIndex, to: samples.endIndex, by: size) {
            let frame = frames.classify(Array(samples[start..<min(start + size, samples.endIndex)]))
            if frame.speech || frame.dbFS > -40 { return false }
        }
        return true
    }
}

import LVCore
import LVDSP

/// One decoded window. Ownership excludes context at overlapping hard cuts.
public struct ASRWindow: Sendable, Equatable {
    public let index: Int
    public let start: Int
    public let end: Int
    public let ownStart: Int
    public let ownEnd: Int

    public init(index: Int, start: Int, end: Int, ownStart: Int, ownEnd: Int) {
        self.index = index
        self.start = start
        self.end = end
        self.ownStart = ownStart
        self.ownEnd = ownEnd
    }

    public var sampleCount: Int { end - start }
}

/// Offline pause selection from transcribe.cpp’s src/arch/parakeet/longform.cpp.
/// The Core ML export has no VAD head. Use the quiet frames from Hex’s level
/// classifier to locate pauses, and bridge a hard cut with 320 ms on each side.
public struct WindowPlanner: Sendable, Equatable {
    public let maxWindowSamples: Int
    private let contextSamples: Int
    private static let minimumPause = CanonicalAudio.sampleRateInt / 5
    private static let minimumPiece = CanonicalAudio.sampleRateInt

    public init(maxWindowSamples: Int = 240_000, contextSamples: Int = 5_120) {
        self.maxWindowSamples = max(1, maxWindowSamples)
        self.contextSamples = min(max(0, contextSamples), (self.maxWindowSamples - 1) / 3)
    }

    public func plan(_ samples: [Float], allowLongForm: Bool = true) -> [ASRWindow] {
        guard !samples.isEmpty else { return [] }
        if samples.count <= maxWindowSamples || !allowLongForm {
            let end = min(samples.count, maxWindowSamples)
            return [ASRWindow(index: 0, start: 0, end: end, ownStart: 0, ownEnd: end)]
        }

        let pauses = quietRanges(samples)
        var windows: [ASRWindow] = []
        var start = 0
        var ownStart = 0
        var firstPause = 0
        while start < samples.count {
            let cap = min(start + maxWindowSamples, samples.count)
            let minimum = ownStart + Self.minimumPiece
            let cut: Int?
            if cap == samples.count {
                cut = cap
            } else {
                while firstPause < pauses.count, pauses[firstPause].upperBound <= minimum { firstPause += 1 }
                cut = pauseCut(pauses[firstPause...], minimum: minimum, cap: cap)
            }

            let ownEnd = cut ?? cap - contextSamples
            let end = cut ?? cap
            windows.append(ASRWindow(index: windows.count, start: start, end: end, ownStart: ownStart, ownEnd: ownEnd))
            ownStart = ownEnd
            start = cut ?? ownEnd - contextSamples
        }
        return windows
    }

    private func pauseCut(_ pauses: ArraySlice<Range<Int>>, minimum: Int, cap: Int) -> Int? {
        var midCut: Int?
        var fullCut: Int?
        for pause in pauses {
            let mid = pause.lowerBound + pause.count / 2
            if mid > cap { break }
            guard mid >= minimum else { continue }
            midCut = mid
            if pause.lowerBound >= minimum, pause.upperBound <= cap { fullCut = mid }
        }
        return fullCut ?? midCut
    }

    private func quietRanges(_ samples: [Float]) -> [Range<Int>] {
        var frames = SpeechFrames()
        var pauses: [Range<Int>] = []
        var quietStart: Int?
        let size = SpeechFrames.frameSamples
        for start in stride(from: 0, to: samples.count, by: size) {
            let end = min(start + size, samples.count)
            let level = frames.classify(Array(samples[start..<end]))
            // The adaptive floor may start inside a held vowel. Steady loud audio is
            // never room tone (Hex src/transcription/engine/streaming.rs, #3456).
            let quiet = level.quiet && level.dbFS <= -40
            if quiet {
                if quietStart == nil { quietStart = start }
            } else if let begin = quietStart {
                if start - begin >= Self.minimumPause { pauses.append(begin..<start) }
                quietStart = nil
            }
        }
        if let begin = quietStart, samples.count - begin >= Self.minimumPause { pauses.append(begin..<samples.count) }
        return pauses
    }
}

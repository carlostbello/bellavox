import Foundation

/// One independently decoded ASR window, in samples of the transcribed span.
/// `start..<end` is the audio fed to the model (ownership plus real context);
/// `ownStart..<ownEnd` is the interval whose words this window owns.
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

/// Long-audio plan (implementation plan §4): audio up to `maxSingleWindowFrames` (14.4 s) is one
/// window; longer audio gets ownership intervals of `ownershipFrames` (11.2 s) with up to
/// `contextFrames` (1.6 s) of real context on each side, truncated at the recording edges. Every
/// boundary except the final end is a multiple of `frameSamples` (1,280 samples, 80 ms).
public struct WindowPlanner: Sendable, Equatable {
    public var frameSamples: Int
    public var maxSingleWindowFrames: Int
    public var ownershipFrames: Int
    public var contextFrames: Int

    public init(frameSamples: Int = 1_280, maxSingleWindowFrames: Int = 180, ownershipFrames: Int = 140, contextFrames: Int = 20) {
        self.frameSamples = max(1, frameSamples)
        self.maxSingleWindowFrames = max(1, maxSingleWindowFrames)
        self.ownershipFrames = max(1, ownershipFrames)
        self.contextFrames = max(0, contextFrames)
    }

    public var maxSingleWindowSamples: Int { maxSingleWindowFrames * frameSamples }
    public var ownershipSamples: Int { ownershipFrames * frameSamples }
    public var contextSamples: Int { contextFrames * frameSamples }
    /// Longest window the multi-window plan can produce.
    public var maxWindowSamples: Int { max(maxSingleWindowSamples, ownershipSamples + 2 * contextSamples) }

    public func plan(sampleCount: Int) -> [ASRWindow] {
        guard sampleCount > 0 else { return [] }
        if sampleCount <= maxSingleWindowSamples {
            return [ASRWindow(index: 0, start: 0, end: sampleCount, ownStart: 0, ownEnd: sampleCount)]
        }
        var windows: [ASRWindow] = []
        var ownStart = 0
        while ownStart < sampleCount {
            let ownEnd = min(ownStart + ownershipSamples, sampleCount)
            let start = max(0, ownStart - contextSamples)
            let end = min(sampleCount, ownEnd + contextSamples)
            windows.append(ASRWindow(index: windows.count, start: start, end: end, ownStart: ownStart, ownEnd: ownEnd))
            ownStart = ownEnd
        }
        return windows
    }
}

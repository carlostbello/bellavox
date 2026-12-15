import Foundation
import LVCore
import LVDSP

/// Hex src/meeting/transcript/chunker.rs. Coordinates are samples on the meeting track.
struct MeetingChunk {
    let start: Int
    let overlap: Int
    let tail: Int
    let samples: [Float]
    var unheard = false
    var micGain: Float = 1

    var end: Int { start + samples.count }
    var isSilent: Bool { MeetingChunkLevel.isSilent(samples[...]) }
}

struct MeetingChunker {
    static let rate = CanonicalAudio.sampleRateInt
    static let frame = SpeechFrames.frameSamples
    static let minimum = 3 * rate
    static let target = 6 * rate
    static let maximum = 14 * rate
    static let overlap = 2 * rate
    static let minimumTail = 3 * rate / 10
    static let readBlock = rate

    private static let valleyFrames = 8
    private static let valleyDropDB: Float = 10

    let source: CaptureSourceID
    private let origin: Int
    private var buffer: [Float] = []
    private var bufferStart = 0
    private var chunkStart = 0
    private var leadingOverlap = 0
    private var segmenter = PauseSegmenter.forMeeting()
    private var pauses: [Int] = []
    private var level = MeetingChunkLevel.TrackLevel()

    init(source: CaptureSourceID, origin: Int = 0) {
        self.source = source
        self.origin = origin
    }

    private var end: Int { bufferStart + buffer.count }
    var fedThrough: Int { origin + end }

    mutating func push(_ samples: [Float]) -> [MeetingChunk] {
        var chunks: [MeetingChunk] = []
        while let chunk = nextChunk() { chunks.append(chunk) }
        var remaining = samples[...]
        while !remaining.isEmpty {
            let count = min(remaining.count, Self.frame - end % Self.frame)
            let input = remaining.prefix(count)
            buffer.append(contentsOf: input)
            if let pause = segmenter.push(input) { pauses.append(pause) }
            remaining = remaining.dropFirst(count)
            if end % Self.frame == 0 {
                if source == .microphone { level.hear(buffer.suffix(Self.frame)) }
                while let chunk = nextChunk() { chunks.append(chunk) }
                segmenter.setPieceStart(chunkStart)
            }
        }
        return chunks
    }

    mutating func finish() -> MeetingChunk? {
        let partial = end % Self.frame
        if source == .microphone, partial > 0 { level.hear(buffer.suffix(partial)) }
        let rest = end >= chunkStart + Self.minimumTail
            ? chunk(from: chunkStart - leadingOverlap, to: end, tail: 0) : nil
        let level = level
        self = Self(source: source, origin: origin)
        self.level = level
        return rest
    }

    private func chunk(from start: Int, to cut: Int, tail: Int) -> MeetingChunk {
        var samples = Array(buffer[(start - bufferStart)..<(cut - bufferStart)])
        let unheard = QuietPieceAudio.heardNothing(samples[...])
        var gain: Float = 1
        if source == .microphone, !MeetingChunkLevel.isSilent(samples[...]) {
            gain = MeetingChunkLevel.raise(&samples, gain: level.gain)
        }
        return MeetingChunk(start: origin + start, overlap: leadingOverlap, tail: tail, samples: samples, unheard: unheard, micGain: gain)
    }

    private mutating func nextChunk() -> MeetingChunk? {
        let limit = chunkStart + Self.maximum
        pauses.removeAll { $0 < chunkStart + Self.minimum }
        let preferred = pauses.first { $0 >= chunkStart + Self.target && $0 <= min(limit, end) }
        let cut: Int
        let tail: Int
        if let boundary = preferred {
            cut = boundary
            tail = 0
        } else if end >= limit {
            if let boundary = quietCut(limit: limit) ?? pauses.last(where: { $0 <= limit }) {
                cut = boundary
                tail = 0
            } else {
                cut = limit
                tail = Self.overlap
            }
        } else {
            return nil
        }
        let result = chunk(from: chunkStart - leadingOverlap, to: cut, tail: tail)
        let keepFrom = cut - tail
        buffer.removeFirst(keepFrom - bufferStart)
        bufferStart = keepFrom
        chunkStart = cut
        leadingOverlap = tail
        segmenter.setPieceStart(chunkStart)
        return result
    }

    private func quietCut(limit: Int) -> Int? {
        let dbs = frameLevels(from: chunkStart, to: limit, size: Self.frame) { Self.decibels(Self.energy($0)) }
        guard let speechDB = Self.speechDB(dbs) else { return nil }
        let width = Self.valleyFrames
        let best = Self.quietRuns(dbs, from: Self.target / Self.frame, below: speechDB - Self.valleyDropDB)
            .filter { $0.count >= width }
            .min {
                Self.valleyScore($0, width: width, levels: dbs)
                    < Self.valleyScore($1, width: width, levels: dbs)
            }
        return best.map { chunkStart + ($0.lowerBound + $0.count / 2) * Self.frame }
    }

    private func frameLevels(from start: Int, to end: Int, size: Int, measure: (ArraySlice<Float>) -> Float) -> [Float] {
        guard end - start >= size else { return [] }
        return stride(from: start - bufferStart, through: end - bufferStart - size, by: size)
            .map { measure(buffer[$0..<($0 + size)]) }
    }

    private static func quietRuns(_ dbs: [Float], from start: Int, below ceiling: Float) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        var index = start
        while index < dbs.count {
            if dbs[index] > ceiling {
                index += 1
                continue
            }
            let begin = index
            while index < dbs.count, dbs[index] <= ceiling { index += 1 }
            runs.append(begin..<index)
        }
        return runs
    }

    private static func valleyScore(_ run: Range<Int>, width: Int, levels: [Float]) -> (Int, Int) {
        let midpoint = run.lowerBound + run.count / 2
        let start = min(max(run.lowerBound, midpoint - width / 2), run.upperBound - width)
        let mean = levels[start..<(start + width)].reduce(0) { $0 + max(-80, $1) } / Float(width)
        return (Int((mean * 10).rounded()), -run.count)
    }

    private static func speechDB(_ levels: [Float]) -> Float? {
        guard !levels.isEmpty else { return nil }
        let speech = levels.sorted()[levels.count * 4 / 5]
        return speech > -55 ? speech : nil
    }

    private static func energy(_ samples: ArraySlice<Float>) -> Float {
        let count = Float(samples.count)
        let mean = samples.reduce(0, +) / count
        let power = samples.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / count
        return power.isFinite ? power : 1
    }

    private static func decibels(_ energy: Float) -> Float { 10 * log10(max(1e-18, energy)) }
}

import Foundation
import LVCore
import LVDSP

/// Hex src/meeting/transcript/chunker.rs. Coordinates are samples on the meeting track.
struct MeetingChunk {
    let start: Int
    let overlap: Int
    let tail: Int
    let samples: [Float]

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
    private static let handoffMinimum = rate * 9 / 5
    private static let handoffLookback = rate * 4 / 5
    private static let handoffLookahead = rate / 10
    private static let handoffDebounce = rate * 4 / 5
    private static let handoffStep = rate / 100
    private static let handoffValleySteps = 8
    private static let handoffValleySamples = handoffStep * handoffValleySteps
    private static let handoffHalfValley = handoffValleySamples / 2

    let source: CaptureSourceID
    private let origin: Int
    private var buffer: [Float] = []
    private var bufferStart = 0
    private var chunkStart = 0
    private var leadingOverlap = 0
    private var segmenter = PauseSegmenter.forMeeting()
    private var pauses: [Int] = []
    private var handoffs: [(sample: Int, flickered: Bool)] = []
    private var lastHandoff: Int?
    private var level = MeetingChunkLevel.TrackLevel()

    init(source: CaptureSourceID, origin: Int = 0) {
        self.source = source
        self.origin = origin
    }

    private var end: Int { bufferStart + buffer.count }
    var fedThrough: Int { origin + end }

    mutating func noteFloorHandoff(at absoluteSample: Int) {
        let sample = absoluteSample - origin
        guard source == .systemAudio, sample >= chunkStart,
              lastHandoff.map({ sample >= $0 }) ?? true else { return }
        let flickered = lastHandoff.map { sample - $0 < Self.handoffDebounce } ?? false
        if flickered, let last = handoffs.indices.last, sample - handoffs[last].sample < Self.handoffDebounce {
            handoffs[last].flickered = true
        }
        lastHandoff = sample
        handoffs.append((sample, flickered))
    }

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
        if source == .microphone, !MeetingChunkLevel.isSilent(samples[...]) {
            MeetingChunkLevel.raise(&samples, gain: level.gain)
        }
        return MeetingChunk(start: origin + start, overlap: leadingOverlap, tail: tail, samples: samples)
    }

    private mutating func nextChunk() -> MeetingChunk? {
        let limit = chunkStart + Self.maximum
        pauses.removeAll { $0 < chunkStart + Self.minimum }
        let preferred = pauses.first { $0 >= chunkStart + Self.target && $0 <= min(limit, end) }
        let cut: Int
        let tail: Int
        if let boundary = nextHandoffCut(limit: limit) ?? preferred {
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

    private mutating func nextHandoffCut(limit: Int) -> Int? {
        guard source == .systemAudio else { return nil }
        while let handoff = handoffs.first {
            if handoff.flickered || handoff.sample < chunkStart + Self.handoffMinimum {
                handoffs.removeFirst()
                continue
            }
            guard handoff.sample <= limit else { break }
            let searchEnd = min(handoff.sample + Self.handoffLookahead, limit)
            guard end >= searchEnd else { break }
            handoffs.removeFirst()
            if let cut = handoffValleyCut(at: handoff.sample, searchEnd: searchEnd) { return cut }
        }
        return nil
    }

    private func handoffValleyCut(at transition: Int, searchEnd: Int) -> Int? {
        let start = max(transition - Self.handoffLookback,
                        chunkStart + Self.handoffMinimum - Self.handoffHalfValley, bufferStart)
        let finish = min(searchEnd, end)
        let step = Self.handoffStep
        let width = Self.handoffValleySteps
        guard finish - start >= Self.handoffValleySamples else { return nil }
        let energies = frameLevels(from: start, to: finish, size: step, measure: Self.energy)
        let dbs = energies.map(Self.decibels)
        let piece = frameLevels(from: chunkStart, to: finish, size: Self.frame) { Self.decibels(Self.energy($0)) }
        if let speechDB = Self.speechDB(piece), let quiet = Self.quietRuns(dbs, from: 0, below: speechDB - Self.valleyDropDB)
            .filter({ $0.count >= width })
            .min(by: { left, right in
                let a = Self.valleyScore(left, width: width, levels: energies, asEnergy: true)
                let b = Self.valleyScore(right, width: width, levels: energies, asEnergy: true)
                return a < b
            }) {
            return start + (quiet.lowerBound + quiet.upperBound) * step / 2
        }
        let offset = transition - start
        let best = (0...(energies.count - width)).min { left, right in
            func score(_ index: Int) -> (Int, Int) {
                let db = Self.decibels(energies[index..<(index + width)].reduce(0, +) / Float(width))
                return (Int((max(-65, db) * 10).rounded()), abs(index * step + Self.handoffHalfValley - offset))
            }
            return score(left) < score(right)
        }
        return best.map { start + $0 * step + Self.handoffHalfValley }
    }

    private func quietCut(limit: Int) -> Int? {
        let dbs = frameLevels(from: chunkStart, to: limit, size: Self.frame) { Self.decibels(Self.energy($0)) }
        guard let speechDB = Self.speechDB(dbs) else { return nil }
        let width = Self.valleyFrames
        let best = Self.quietRuns(dbs, from: Self.target / Self.frame, below: speechDB - Self.valleyDropDB)
            .filter { $0.count >= width }
            .min {
                Self.valleyScore($0, width: width, levels: dbs, asEnergy: false)
                    < Self.valleyScore($1, width: width, levels: dbs, asEnergy: false)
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

    private static func valleyScore(_ run: Range<Int>, width: Int, levels: [Float], asEnergy: Bool) -> (Int, Int) {
        let midpoint = run.lowerBound + run.count / 2
        let start = min(max(run.lowerBound, midpoint - width / 2), run.upperBound - width)
        let window = levels[start..<(start + width)]
        let mean = window.reduce(0) { $0 + (asEnergy ? $1 : max(-80, $1)) } / Float(width)
        let score = asEnergy ? max(-65, decibels(mean)) * 2 : mean * 10
        return (Int(score.rounded()), -run.count)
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

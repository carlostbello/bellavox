import Foundation

/// Hex src/meeting/chunk_level.rs. The gate and gain use captured audio, before raising a chunk.
enum MeetingChunkLevel {
    static let frameSamples = 320

    static func isSilent(_ samples: ArraySlice<Float>) -> Bool {
        for start in stride(from: samples.startIndex, to: samples.endIndex, by: frameSamples) {
            let frame = samples[start..<min(start + frameSamples, samples.endIndex)]
            if meanSquare(frame) >= 0.000001 { return false }
        }
        return true
    }

    private static func meanSquare(_ frame: ArraySlice<Float>) -> Float {
        frame.reduce(0) { $0 + $1 * $1 } / Float(frame.count)
    }

    struct TrackLevel {
        private struct Block {
            var loudest: Float = -.infinity
            var second: Float = -.infinity

            mutating func hear(_ db: Float) {
                if db > loudest {
                    second = loudest
                    loudest = db
                } else if db > second {
                    second = db
                }
            }
        }

        private var blocks: [Block] = []
        private var current = Block()
        private var samples = 0

        mutating func hear(_ captured: ArraySlice<Float>) {
            for start in stride(from: captured.startIndex, to: captured.endIndex, by: frameSamples) {
                let frame = captured[start..<min(start + frameSamples, captured.endIndex)]
                current.hear(10 * log10(max(1e-12, MeetingChunkLevel.meanSquare(frame))))
                samples += frame.count
                if samples >= 16_000 {
                    samples -= 16_000
                    if blocks.count == 60 { blocks.removeFirst() }
                    blocks.append(current)
                    current = Block()
                }
            }
        }

        var gain: Float {
            let loud = blocks.reduce(current.second) { max($0, $1.second) }
            guard loud >= -60, loud < -35 else { return 1 }
            return pow(10, min(-20 - loud, 30) / 20)
        }
    }

    @discardableResult
    static func raise(_ samples: inout [Float], gain: Float) -> Float {
        guard gain > 1 else { return 1 }
        let peak = samples.reduce(Float.zero) { max($0, abs($1)) }
        let limited = peak > 0 ? min(gain, 0.891 / peak) : gain
        guard limited > 1 else { return 1 }
        for index in samples.indices { samples[index] = min(1, max(-1, samples[index] * limited)) }
        return limited
    }
}

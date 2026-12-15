import Accelerate
import Foundation
import LVCore

/// Experimental, per-ASR-chunk subtraction of a strongly correlated delayed system signal.
/// No adaptive state crosses a chunk or meeting. The CAF is never changed.
enum ReferenceReduction {
    static func input(_ chunk: MeetingChunk, id: MeetingID, store: any MeetingStoring) async -> [Float] {
        guard !chunk.isSilent,
              let reference = try? await store.readTrack(id, source: .systemAudio, frames: chunk.start..<chunk.end),
              reference.count == chunk.samples.count else { return chunk.samples }
        return reduce(chunk.samples, reference: reference, micGain: chunk.micGain)
    }

    private struct Fit {
        let lag: Int
        let gain: Float
    }

    static func reduce(_ mic: [Float], reference: [Float], micGain: Float = 1) -> [Float] {
        guard mic.count == reference.count, (16000...MeetingChunker.maximum + MeetingChunker.overlap).contains(mic.count),
              micGain >= 1, micGain.isFinite, mic.allSatisfy(\.isFinite), reference.allSatisfy(\.isFinite) else { return mic }
        var power = [0.0]
        power.reserveCapacity(reference.count + 1)
        for x in reference { power.append(power[power.count - 1] + Double(x) * Double(x)) }
        guard power.last! > 0.1,
              let direct = fit(mic, reference, power, lags: -8000...19200, limit: micGain * 0.45) else { return mic }
        let residual = subtract(mic, reference, direct)
        let reflection = fit(residual, reference, power, lags: (direct.lag + 16)...(direct.lag + 1600),
                             limit: direct.gain * 0.5, minimum: 2)
        // Fit both paths together on clean windows only. A weaker secondary peak can
        // otherwise bias the direct gain, leaving a quieter but still recognizable copy.
        guard let (primary, secondary) = refine(mic, reference, direct, reflection) else { return mic }
        return subtract(mic, reference, primary, secondary)
    }

    private static func refine(_ mic: [Float], _ ref: [Float], _ direct: Fit, _ reflection: Fit?) -> (Fit, Fit?)? {
        var estimates: [(Float, Float)] = []
        let start = max(0, reflection?.lag ?? direct.lag)
        let stop = min(mic.count, mic.count + direct.lag)
        for i in stride(from: start, through: stop - 512, by: 512) {
            var xx = 0.0, xy = 0.0, yy = 0.0, xm = 0.0, ym = 0.0, mm = 0.0
            for j in i..<(i + 512) {
                let x = Double(ref[j - direct.lag])
                let y = reflection.map { Double(ref[j - $0.lag]) } ?? 0
                let m = Double(mic[j])
                xx += x*x
                xy += x*y
                yy += y*y
                xm += x*m
                ym += y*m
                mm += m*m
            }
            guard xx > 0.001, mm > 0.0001 else { continue }
            let determinant = xx*yy - xy*xy
            guard reflection == nil || determinant > 1e-6 else { continue }
            let a = reflection == nil ? xm / xx : (xm*yy - ym*xy) / determinant
            let b = reflection == nil ? 0 : (ym*xx - xm*xy) / determinant
            guard abs(Float(a) - direct.gain) < direct.gain * 0.15, b >= 0, b <= a * 0.5,
                  mm - a*xm - b*ym < 0.001 * mm else { continue }
            estimates.append((Float(a), Float(b)))
        }
        guard estimates.count >= 4 else { return nil }
        let mid = estimates.count / 2
        let a = estimates.map(\.0).sorted()[mid], b = estimates.map(\.1).sorted()[mid]
        guard estimates.filter({ abs($0.0 - a) + abs($0.1 - b) < a * 0.03 }).count * 4 >= estimates.count * 3 else { return nil }
        return (Fit(lag: direct.lag, gain: a), reflection.map { Fit(lag: $0.lag, gain: b) })
    }

    /// Vote on sample delay across independent 32 ms windows. A short coincidental match,
    /// varying delay or inconsistent gain leaves the original microphone signal in place.
    private static func fit(_ mic: [Float], _ ref: [Float], _ power: [Double],
                            lags: ClosedRange<Int>, limit: Float, minimum: Int = 4) -> Fit? {
        let width = 512
        var votes: [Int: [Float]] = [:]
        let step = minimum == 2 ? 1024 : max(1280, mic.count / 64)
        for block in stride(from: 0, through: mic.count - width, by: step) {
            guard !Task.isCancelled else { return nil }
            var start = block
            var energy: Float = 0
            for i in stride(from: block, through: min(block + step, mic.count) - width, by: width) {
                var e: Float = 0
                mic.withUnsafeBufferPointer { vDSP_svesq($0.baseAddress! + i, 1, &e, vDSP_Length(width)) }
                if e > energy { start = i; energy = e }
            }
            guard energy > 0.0005 else { continue }
            let lo = max(0, start - lags.upperBound)
            let hi = min(ref.count - width, start - lags.lowerBound)
            guard hi >= lo else { continue }
            var dots = [Float](repeating: 0, count: hi - lo + 1)
            let count = dots.count
            ref.withUnsafeBufferPointer { r in
                mic.withUnsafeBufferPointer { m in
                    vDSP_conv(r.baseAddress! + lo, 1, m.baseAddress! + start, 1, &dots, 1, vDSP_Length(count), vDSP_Length(width))
                }
            }
            var best: Float = 0.76 * 0.76
            var winner: Fit?
            for i in dots.indices where dots[i] > 0 {
                let j = lo + i
                let p = Float(power[j + width] - power[j])
                guard p > 0.001 else { continue }
                let squared = dots[i] * dots[i] / (energy * p)
                if squared > best {
                    best = squared
                    winner = Fit(lag: start - j, gain: dots[i] / p)
                }
            }
            if let winner { votes[winner.lag, default: []].append(winner.gain) }
        }
        guard let (lag, gains) = votes.max(by: { $0.value.count < $1.value.count }),
              gains.count >= minimum, gains.count * 5 >= votes.values.reduce(0, { $0 + $1.count }) * 3 else { return nil }
        let median = gains.sorted()[gains.count / 2]
        guard median <= limit, median > 0.005,
              gains.filter({ abs($0 - median) <= median * 0.18 }).count * 4 >= gains.count * 3 else { return nil }
        return Fit(lag: lag, gain: median)
    }

    private static func subtract(_ mic: [Float], _ ref: [Float], _ fit: Fit, _ reflection: Fit? = nil) -> [Float] {
        var result = mic
        for start in stride(from: max(0, fit.lag), to: min(mic.count, ref.count + fit.lag), by: 320) {
            let end = min(start + 320, mic.count, ref.count + fit.lag)
            var before: Float = 0
            var after: Float = 0
            for i in start..<end {
                // Never synthesize speech into a digital mute or gap.
                if mic[i] == 0 { continue }
                result[i] = mic[i] - ref[i - fit.lag] * fit.gain
                if let reflection, ref.indices.contains(i - reflection.lag) {
                    result[i] -= ref[i - reflection.lag] * reflection.gain
                }
                before += mic[i] * mic[i]
                after += result[i] * result[i]
            }
            if after > before { result[start..<end] = mic[start..<end] }
        }
        return result
    }
}

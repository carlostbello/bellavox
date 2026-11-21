import Accelerate
import Foundation

/// Log-mel frontend for the Streaming Sortformer diarizer (docs/implementation-plan.md §4).
///
/// Parameters (NeMo `AudioToMelSpectrogramPreprocessor` as configured for Sortformer):
/// - 16 kHz mono input, no dither, no per-feature normalisation.
/// - Pre-emphasis `y[n] = x[n] - 0.97 * x[n-1]`, `y[0] = x[0]`. The previous sample is carried
///   across every frame boundary because frames are computed from the whole pre-emphasised stream.
/// - Zero ("constant") centre padding of `nFFT / 2 = 256` samples on each side of the whole stream.
/// - Symmetric 400-sample Hann window (`torch.hann_window(400, periodic=False)`), centred in a
///   512-point frame (56 zeros on each side), hop 160.
/// - Unnormalised DFT (torch.stft convention), power spectrum `|X|^2`, 257 bins.
/// - 128 Slaney-scale, Slaney area-normalised triangular filters over 0–8 kHz (librosa
///   `filters.mel(sr: 16000, n_fft: 512, n_mels: 128, htk: false, norm: "slaney")`), computed here in
///   Double and stored as Float.
/// - `ln(mel + 2^-24)`.
///
/// Frame count: `frameCount(N) = 1 + floor(N / 160)` for `N > 0` (0 for empty input). This is the
/// torch.stft `center=True` count and NeMo's `get_seq_len` with `pad = n_fft/2`.
/// OPEN PARITY QUESTION: FluidAudio's helper counts `1 + floor((N + 512 - 400) / 160)`, which differs
/// for some `N`. Which convention the pinned Core ML conversion was traced with must be settled with
/// golden vectors on the approved runner before any DER number is trusted.
///
/// Frame `t` covers stream samples `[t*160 - 200, t*160 + 200)` under the window, so any frame range
/// can be computed independently and chunking never changes the resulting mel sequence.
public struct SortformerMelFrontend: Sendable {
    public static let sampleRate = 16_000
    public static let nFFT = 512
    public static let windowLength = 400
    public static let hopLength = 160
    public static let melBins = 128
    public static let spectrumBins = 257
    public static let preEmphasis: Float = 0.97
    /// 2^-24, added before the natural log.
    public static let logGuard: Float = 1.0 / 16_777_216.0
    public static let minFrequency: Double = 0
    public static let maxFrequency: Double = 8_000

    /// Offset of the first window sample inside the 512-point frame: (512 - 400) / 2.
    static let windowOffset = (nFFT - windowLength) / 2
    /// Signal index of window sample 0 for frame t is `t * hop - windowStartLead`
    /// (centre padding 256 minus window offset 56).
    static let windowStartLead = nFFT / 2 - windowOffset

    /// Symmetric Hann window of 400 samples.
    public let window: [Float]
    /// `[melBins][spectrumBins]` filter weights.
    public let filterbank: [[Float]]
    /// Bin-major transpose `[spectrumBins * melBins]` used by `vDSP_mmul`.
    private let filterbankTransposed: [Float]

    public init() {
        window = Self.makeSymmetricHann(length: Self.windowLength)
        let fb = Self.makeSlaneyFilterbank(
            sampleRate: Double(Self.sampleRate), nFFT: Self.nFFT, melCount: Self.melBins,
            minFrequency: Self.minFrequency, maxFrequency: Self.maxFrequency)
        filterbank = fb
        var transposed = [Float](repeating: 0, count: Self.spectrumBins * Self.melBins)
        for m in 0..<Self.melBins {
            for k in 0..<Self.spectrumBins {
                transposed[k * Self.melBins + m] = fb[m][k]
            }
        }
        filterbankTransposed = transposed
    }

    /// Number of mel frames for `sampleCount` samples (see type documentation).
    public static func frameCount(sampleCount: Int) -> Int {
        sampleCount <= 0 ? 0 : 1 + sampleCount / hopLength
    }

    /// Whole-signal log-mel: `[frames][128]`.
    public func compute(_ samples: [Float]) -> [[Float]] {
        let count = Self.frameCount(sampleCount: samples.count)
        let flat = computeFrames(samples, range: 0..<count)
        var rows: [[Float]] = []
        rows.reserveCapacity(count)
        for t in 0..<count {
            rows.append(Array(flat[(t * Self.melBins)..<((t + 1) * Self.melBins)]))
        }
        return rows
    }

    /// Log-mel for frames `range` of the whole-stream sequence, row-major `[range.count * 128]`.
    /// Identical to the corresponding rows of `compute(samples)`. The range is clamped to the valid
    /// frame count.
    public func computeFrames(_ samples: [Float], range: Range<Int>) -> [Float] {
        let total = Self.frameCount(sampleCount: samples.count)
        let lower = min(max(range.lowerBound, 0), total)
        let upper = min(max(range.upperBound, lower), total)
        let frames = upper - lower
        var output = [Float](repeating: 0, count: frames * Self.melBins)
        if frames == 0 { return output }

        let log2n = vDSP_Length(9)  // 512
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            preconditionFailure("vDSP_create_fftsetup failed")
        }
        defer { vDSP_destroy_fftsetup(setup) }

        let half = Self.nFFT / 2
        let melCount = Self.melBins
        let binCount = Self.spectrumBins
        let hop = Self.hopLength
        let lead = Self.windowStartLead
        let offset = Self.windowOffset
        let winLen = Self.windowLength
        let coefficient = Self.preEmphasis
        let guardValue = Self.logGuard
        let sampleCount = samples.count

        var frame = [Float](repeating: 0, count: Self.nFFT)
        var realPart = [Float](repeating: 0, count: half)
        var imagPart = [Float](repeating: 0, count: half)
        var power = [Float](repeating: 0, count: binCount)
        var mel = [Float](repeating: 0, count: melCount)

        samples.withUnsafeBufferPointer { x in
            for row in 0..<frames {
                let t = lower + row
                let base = t * hop - lead
                // Windowed, pre-emphasised frame; positions outside the window stay zero.
                for m in 0..<winLen {
                    let n = base + m
                    var y: Float = 0
                    if n >= 0 && n < sampleCount {
                        y = n == 0 ? x[0] : x[n] - coefficient * x[n - 1]
                    }
                    frame[offset + m] = y * window[m]
                }

                realPart.withUnsafeMutableBufferPointer { rp in
                    imagPart.withUnsafeMutableBufferPointer { ip in
                        var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                        frame.withUnsafeBufferPointer { fp in
                            fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { cp in
                                vDSP_ctoz(cp, 2, &split, 1, vDSP_Length(half))
                            }
                        }
                        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                        // vDSP's real forward FFT is scaled by 2 relative to the plain DFT.
                        // Packed layout: realp[0] = DC, imagp[0] = Nyquist.
                        let dc = rp[0] * 0.5
                        let nyquist = ip[0] * 0.5
                        power[0] = dc * dc
                        power[half] = nyquist * nyquist
                        for k in 1..<half {
                            let re = rp[k] * 0.5
                            let im = ip[k] * 0.5
                            power[k] = re * re + im * im
                        }
                    }
                }

                power.withUnsafeBufferPointer { pp in
                    filterbankTransposed.withUnsafeBufferPointer { fb in
                        mel.withUnsafeMutableBufferPointer { mp in
                            vDSP_mmul(pp.baseAddress!, 1, fb.baseAddress!, 1, mp.baseAddress!, 1,
                                      1, vDSP_Length(melCount), vDSP_Length(binCount))
                        }
                    }
                }

                let outBase = row * melCount
                for m in 0..<melCount {
                    output[outBase + m] = log(mel[m] + guardValue)
                }
            }
        }
        return output
    }

    // MARK: - Window and filterbank

    /// `w[n] = 0.5 - 0.5 cos(2 pi n / (N - 1))`.
    public static func makeSymmetricHann(length: Int) -> [Float] {
        guard length > 1 else { return [Float](repeating: 1, count: max(length, 0)) }
        let denominator = Double(length - 1)
        return (0..<length).map { n in
            Float(0.5 - 0.5 * cos(2 * Double.pi * Double(n) / denominator))
        }
    }

    /// Slaney mel scale (librosa `hz_to_mel(htk=False)`): linear below 1 kHz, logarithmic above.
    public static func hzToMel(_ hz: Double) -> Double {
        let fSp = 200.0 / 3.0
        let minLogHz = 1_000.0
        let minLogMel = minLogHz / fSp
        let logStep = log(6.4) / 27.0
        if hz >= minLogHz {
            return minLogMel + log(hz / minLogHz) / logStep
        }
        return hz / fSp
    }

    /// Inverse of `hzToMel` (librosa `mel_to_hz(htk=False)`).
    public static func melToHz(_ mel: Double) -> Double {
        let fSp = 200.0 / 3.0
        let minLogHz = 1_000.0
        let minLogMel = minLogHz / fSp
        let logStep = log(6.4) / 27.0
        if mel >= minLogMel {
            return minLogHz * exp(logStep * (mel - minLogMel))
        }
        return fSp * mel
    }

    /// Edge/centre frequencies (Hz) of the `melCount + 2` filter knots.
    public static func melKnotFrequencies(melCount: Int, minFrequency: Double, maxFrequency: Double) -> [Double] {
        let lo = hzToMel(minFrequency)
        let hi = hzToMel(maxFrequency)
        let n = melCount + 2
        return (0..<n).map { i in
            if i == n - 1 { return melToHz(hi) }
            return melToHz(lo + (hi - lo) * Double(i) / Double(n - 1))
        }
    }

    /// librosa-compatible Slaney filterbank `[melCount][nFFT/2 + 1]`.
    public static func makeSlaneyFilterbank(sampleRate: Double, nFFT: Int, melCount: Int,
                                            minFrequency: Double, maxFrequency: Double) -> [[Float]] {
        let binCount = nFFT / 2 + 1
        let fftFrequencies = (0..<binCount).map { Double($0) * sampleRate / Double(nFFT) }
        let knots = melKnotFrequencies(melCount: melCount, minFrequency: minFrequency, maxFrequency: maxFrequency)
        var weights = [[Float]](repeating: [Float](repeating: 0, count: binCount), count: melCount)
        for i in 0..<melCount {
            let lowerWidth = knots[i + 1] - knots[i]
            let upperWidth = knots[i + 2] - knots[i + 1]
            let enorm = 2.0 / (knots[i + 2] - knots[i])
            for k in 0..<binCount {
                let lower = (fftFrequencies[k] - knots[i]) / lowerWidth
                let upper = (knots[i + 2] - fftFrequencies[k]) / upperWidth
                let w = max(0, min(lower, upper))
                weights[i][k] = Float(w * enorm)
            }
        }
        return weights
    }

    /// Centre frequency (Hz) of each mel filter.
    public static func filterCenterFrequencies() -> [Double] {
        let knots = melKnotFrequencies(melCount: melBins, minFrequency: minFrequency, maxFrequency: maxFrequency)
        return Array(knots[1...melBins])
    }
}

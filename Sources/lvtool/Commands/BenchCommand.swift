import Foundation
import LVCapture
import LVCore
import LVInference
import LVModelAssets

/// `lvtool bench [--runs N] [<audio>] [--manifest <path>]`
///
/// Cold load (asset verification + Core ML load) through the scheduler's prewarm, then one first
/// transcription (may include on-device model specialization), then N warm runs. Prints seconds
/// and real-time factor (elapsed / audio duration) per run. Without an audio file, a
/// deterministic 10 s synthetic signal is used (timing only, no accuracy meaning).
enum BenchCommand {
    static let usage = """
    usage: lvtool bench [--runs N] [<audio>] [--manifest <path>]
      --runs N   warm runs after the first transcription (default 5)
    """

    static func run(_ args: [String]) async -> Int32 {
        if hasFlag(args, "--help") || hasFlag(args, "-h") {
            print(usage)
            return 0
        }
        var runs = 5
        if let raw = argValue(args, "--runs") {
            guard let value = Int(raw), value >= 1 else {
                printError(usage)
                return 64
            }
            runs = value
        }
        let positional = positionalArgs(args, valueFlags: ["--runs", "--manifest"])
        guard positional.count <= 1 else {
            printError(usage)
            return 64
        }

        let samples: [Float]
        if let path = positional.first {
            do {
                samples = try AudioFileLoader.loadCanonical(URL(fileURLWithPath: path))
            } catch {
                printError("cannot read audio file: \(describe(error))")
                return 64
            }
        } else {
            printError("no audio file given: using a 10 s synthetic signal (timing only)")
            samples = syntheticSignal(seconds: 10)
        }
        let span = AudioSpan(samples: samples, start: HostTime(nanos: 0))
        let audioSeconds = span.duration
        guard audioSeconds > 0 else {
            printError("audio file is empty")
            return 64
        }

        let store: ModelAssetStore
        do {
            store = try loadAssetStore(args)
        } catch {
            printError(describe(error))
            return exitCode(for: error)
        }

        let scheduler = InferenceScheduler(factory: CoreMLEngineFactory(assets: store))
        let coldStart = ContinuousClock.now
        await scheduler.prewarm([.asr])
        let coldLoad = TranscribeCommand.seconds(ContinuousClock.now - coldStart)
        if case .failed(_, let error) = scheduler.currentStatus {
            await scheduler.shutdown()
            printError("model load failed: \(describe(error))")
            return error.exitCode
        }
        print(String(format: "audio: %.2f s", audioSeconds))
        print(String(format: "cold load (verify + Core ML load): %.3f s", coldLoad))

        var timings: [Double] = []
        for run in 0...runs {
            let started = ContinuousClock.now
            do {
                _ = try await scheduler.transcribe(span, job: JobID(), priority: .dictation, options: ASROptions())
            } catch {
                await scheduler.shutdown()
                printError("transcription failed: \(describe(error))")
                return exitCode(for: error)
            }
            let elapsed = TranscribeCommand.seconds(ContinuousClock.now - started)
            if run == 0 {
                print(String(format: "first run: %.3f s, RTF %.4f", elapsed, elapsed / audioSeconds))
            } else {
                timings.append(elapsed)
                print(String(format: "warm run %d: %.3f s, RTF %.4f", run, elapsed, elapsed / audioSeconds))
            }
        }
        await scheduler.shutdown()

        let sorted = timings.sorted()
        let mean = timings.reduce(0, +) / Double(timings.count)
        let median = sorted[sorted.count / 2]
        print(String(format: "warm: mean %.3f s, median %.3f s, min %.3f s, max %.3f s, mean RTF %.4f",
                     mean, median, sorted.first ?? 0, sorted.last ?? 0, mean / audioSeconds))
        return 0
    }

    /// Deterministic amplitude-modulated harmonic signal, well above the silence gate.
    static func syntheticSignal(seconds: Double) -> [Float] {
        let count = Int(seconds * CanonicalAudio.sampleRate)
        return (0..<count).map { i in
            let t = Double(i) / CanonicalAudio.sampleRate
            let envelope = 0.5 + 0.5 * sin(2 * Double.pi * 3 * t)
            let tone = sin(2 * Double.pi * 220 * t) + 0.5 * sin(2 * Double.pi * 440 * t) + 0.25 * sin(2 * Double.pi * 880 * t)
            return Float(0.15 * envelope * tone)
        }
    }
}

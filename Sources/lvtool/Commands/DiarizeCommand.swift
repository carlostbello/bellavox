import Foundation
import LVCapture
import LVCore
import LVDiarization
import LVInference

/// `lvtool diarize <wav> [--min-speakers N] [--rttm-out path] [--manifest path]`
///
/// Diarizes one canonical track with the real Sortformer model through the inference scheduler,
/// prints turns and RTTM to stdout, and exits 2 when fewer distinct speakers than `--min-speakers`
/// were found. Exit codes follow docs/implementation-plan.md §7.
enum DiarizeCommand {
    static let usage = "usage: lvtool diarize <wav> [--min-speakers N] [--rttm-out path] [--manifest path]"

    struct Arguments {
        var wavPath: String
        var minSpeakers: Int
        var rttmOut: String?
        var manifestPath: String?
    }

    static func run(_ args: [String]) async -> Int32 {
        let parsed: Arguments
        switch parse(args) {
        case .success(let value):
            parsed = value
        case .help:
            print(usage)
            return 0
        case .failure(let message):
            printError(message)
            printError(usage)
            return 64
        }

        do {
            let store = try loadAssetStore(parsed.manifestPath.map { ["--manifest", $0] } ?? [])
            let factory = CoreMLEngineFactory(assets: store)
            let scheduler = InferenceScheduler(factory: factory)
            let url = URL(fileURLWithPath: parsed.wavPath)
            let samples: [Float]
            do {
                samples = try AudioFileLoader.loadCanonical(url)
            } catch {
                printError("cannot read audio file: \(describe(error))")
                return 64
            }
            let span = AudioSpan(samples: samples, start: HostTime(nanos: 0))

            let clock = ContinuousClock()
            let started = clock.now
            let result: DiarizationResult
            do {
                result = try await scheduler.diarize(span, job: JobID(), options: DiarizationOptions(),
                                                     progress: { _ in })
            } catch {
                await scheduler.shutdown()
                throw error
            }
            await scheduler.shutdown()
            let elapsed = clock.now - started

            let fileID = url.deletingPathExtension().lastPathComponent
            let rttm = rttmLines(result.turns, fileID: fileID)
            let audioSeconds = Double(samples.count) / CanonicalAudio.sampleRate
            let saturation = result.saturated ? " (saturated: all slots used)" : ""
            print("audio \(fixed(audioSeconds, 2)) s, \(result.frameProbabilities.count) frames at "
                + "\(fixed(result.framePeriod, 2)) s, \(result.turns.count) turns, \(result.speakerCount) speakers"
                + saturation)
            print("elapsed \(elapsed)")
            for turn in result.turns {
                print("speaker_\(turn.speaker + 1) \(fixed(turn.start, 2)) \(fixed(turn.end, 2)) "
                    + "mean \(fixed(Double(turn.meanProbability), 3))")
            }
            for line in rttm { print(line) }

            if let out = parsed.rttmOut {
                let text = rttm.joined(separator: "\n") + (rttm.isEmpty ? "" : "\n")
                try text.write(to: URL(fileURLWithPath: out), atomically: true, encoding: .utf8)
            }

            if result.speakerCount < parsed.minSpeakers {
                printError("assertion failed: \(result.speakerCount) speakers < --min-speakers \(parsed.minSpeakers)")
                return 2
            }
            return 0
        } catch {
            printError("diarize failed: \(describe(error))")
            return exitCode(for: error)
        }
    }

    enum ParseResult {
        case success(Arguments)
        case help
        case failure(String)
    }

    /// `args` are the arguments after `diarize` (see main.swift).
    static func parse(_ args: [String]) -> ParseResult {
        var wav: String?
        var minSpeakers = 0
        var rttmOut: String?
        var manifestPath: String?
        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--min-speakers":
                guard i + 1 < args.count, let n = Int(args[i + 1]), n >= 0 else {
                    return .failure("--min-speakers needs a non-negative integer")
                }
                minSpeakers = n
                i += 2
            case "--rttm-out":
                guard i + 1 < args.count else { return .failure("--rttm-out needs a path") }
                rttmOut = args[i + 1]
                i += 2
            case "--manifest":
                guard i + 1 < args.count else { return .failure("--manifest needs a path") }
                manifestPath = args[i + 1]
                i += 2
            case "-h", "--help":
                return .help
            default:
                if arg.hasPrefix("-") { return .failure("unknown option \(arg)") }
                guard wav == nil else { return .failure("unexpected argument \(arg)") }
                wav = arg
                i += 1
            }
        }
        guard let wavPath = wav else { return .failure("missing <wav>") }
        return .success(Arguments(wavPath: wavPath, minSpeakers: minSpeakers, rttmOut: rttmOut, manifestPath: manifestPath))
    }

    /// NIST RTTM: `SPEAKER <file> 1 <start> <duration> <NA> <NA> <speaker> <NA> <NA>`.
    static func rttmLines(_ turns: [SpeakerTurn], fileID: String) -> [String] {
        let safeID = fileID.isEmpty ? "audio" : fileID.replacingOccurrences(of: " ", with: "_")
        return turns.map { turn in
            "SPEAKER \(safeID) 1 \(fixed(turn.start, 3)) \(fixed(max(0, turn.end - turn.start), 3)) "
                + "<NA> <NA> speaker_\(turn.speaker + 1) <NA> <NA>"
        }
    }

    static func fixed(_ value: Double, _ digits: Int) -> String {
        String(format: "%.\(digits)f", value)
    }
}

import Foundation
import LVCapture
import LVCore
import LVInference
import LVModelAssets

/// `lvtool transcribe <audio> [--json] [--expect-file <txt> [--max-wer <x>]] [--expect-empty]
/// [--assert-monotonic] [--manifest <path>]`
///
/// Verification tool: prints the transcript (or JSON words) on stdout. Exit 0 pass, 2 assertion
/// failed, `ModelError.exitCode` on model errors, 64 usage / unreadable input.
enum TranscribeCommand {
    static let usage = """
    usage: lvtool transcribe <audio> [--json] [--expect-file <txt> [--max-wer <x>]] [--expect-empty]
                             [--assert-monotonic] [--manifest <path>]
      --json              print text, words and timing as JSON
      --expect-file f     compare with the reference transcript in f (word error rate)
      --max-wer x         maximum allowed WER with --expect-file (default 0.08)
      --expect-empty      require the result to be empty (silence rejected)
      --assert-monotonic  require ordered, bounded word and token timestamps
    """

    static let defaultMaxWER = 0.08

    static func run(_ args: [String]) async -> Int32 {
        if hasFlag(args, "--help") || hasFlag(args, "-h") {
            print(usage)
            return 0
        }
        let positional = positionalArgs(args, valueFlags: ["--expect-file", "--max-wer", "--manifest"])
        guard positional.count == 1 else {
            printError(usage)
            return 64
        }
        let expectFile = argValue(args, "--expect-file")
        var maxWER = defaultMaxWER
        if let raw = argValue(args, "--max-wer") {
            guard expectFile != nil, let value = Double(raw), value >= 0 else {
                printError(usage)
                return 64
            }
            maxWER = value
        }
        let asJSON = hasFlag(args, "--json")
        let expectEmpty = hasFlag(args, "--expect-empty")
        let assertMonotonic = hasFlag(args, "--assert-monotonic")

        let samples: [Float]
        do {
            samples = try AudioFileLoader.loadCanonical(URL(fileURLWithPath: positional[0]))
        } catch {
            printError("cannot read audio file: \(describe(error))")
            return 64
        }
        var reference: String?
        if let expectFile {
            do {
                reference = try String(contentsOf: URL(fileURLWithPath: expectFile), encoding: .utf8)
            } catch {
                printError("cannot read reference transcript: \(describe(error))")
                return 64
            }
        }

        let store: ModelAssetStore
        do {
            store = try loadAssetStore(args)
        } catch {
            printError(describe(error))
            return exitCode(for: error)
        }

        let scheduler = InferenceScheduler(factory: CoreMLEngineFactory(assets: store))
        let span = AudioSpan(samples: samples, start: HostTime(nanos: 0))
        let audioSeconds = span.duration
        let started = ContinuousClock.now
        let result: ASRResult
        do {
            result = try await scheduler.transcribe(span, job: JobID(), priority: .dictation, options: ASROptions())
        } catch {
            await scheduler.shutdown()
            printError("transcription failed: \(describe(error))")
            return exitCode(for: error)
        }
        let elapsed = seconds(ContinuousClock.now - started)
        await scheduler.shutdown()

        if asJSON {
            let output = TranscriptOutput(text: result.text, rejectedAsSilence: result.rejectedAsSilence,
                                          meanConfidence: result.meanConfidence, audioSeconds: audioSeconds,
                                          elapsedSeconds: elapsed, words: result.words)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            do {
                let data = try encoder.encode(output)
                print(String(decoding: data, as: UTF8.self))
            } catch {
                printError("cannot encode JSON output")
                return 1
            }
        } else {
            print(result.text)
        }
        printError(String(format: "audio %.2f s, elapsed %.3f s (includes model verification and load), RTF %.3f",
                          audioSeconds, elapsed, audioSeconds > 0 ? elapsed / audioSeconds : 0))

        var failures: [String] = []
        if let reference {
            let wer = wordErrorRate(reference: reference, hypothesis: result.text)
            printError(String(format: "WER %.4f (max %.4f)", wer, maxWER))
            if wer > maxWER { failures.append(String(format: "WER %.4f exceeds %.4f", wer, maxWER)) }
        }
        if expectEmpty && !result.text.isEmpty {
            failures.append("expected an empty result, got \(result.words.count) words")
        }
        if assertMonotonic {
            failures += timestampViolations(result, audioSeconds: audioSeconds)
        }
        for failure in failures { printError("ASSERTION FAILED: \(failure)") }
        return failures.isEmpty ? 0 : 2
    }

    struct TranscriptOutput: Encodable {
        let text: String
        let rejectedAsSilence: Bool
        let meanConfidence: Float
        let audioSeconds: Double
        let elapsedSeconds: Double
        let words: [TimedWord]
    }

    // MARK: - Checks

    /// Word starts non-decreasing, each word `start <= end <= audio + one frame`, token starts
    /// non-decreasing. Messages carry indices only, never transcript text.
    static func timestampViolations(_ result: ASRResult, audioSeconds: Double) -> [String] {
        var violations: [String] = []
        if result.words.isEmpty { violations.append("no timed words to check") }
        let limit = audioSeconds + 0.08 + 1e-6
        for (i, word) in result.words.enumerated() {
            if !word.start.isFinite || !word.end.isFinite || word.start < 0 || word.start > word.end {
                violations.append("word \(i) has an invalid interval")
            }
            if word.end > limit { violations.append("word \(i) ends after the audio") }
            if i > 0, word.start < result.words[i - 1].start {
                violations.append("word \(i) starts before word \(i - 1)")
            }
        }
        for i in result.tokens.indices.dropFirst() where result.tokens[i].start < result.tokens[i - 1].start {
            violations.append("token \(i) starts before token \(i - 1)")
        }
        return violations
    }

    /// Word-level Levenshtein distance over lowercased, punctuation-stripped words, divided by
    /// the reference word count.
    static func wordErrorRate(reference: String, hypothesis: String) -> Double {
        let ref = normalizedWords(reference)
        let hyp = normalizedWords(hypothesis)
        if ref.isEmpty { return hyp.isEmpty ? 0 : 1 }
        var previous = Array(0...hyp.count)
        var current = [Int](repeating: 0, count: hyp.count + 1)
        for i in 1...ref.count {
            current[0] = i
            if !hyp.isEmpty {
                for j in 1...hyp.count {
                    let substitution = previous[j - 1] + (ref[i - 1] == hyp[j - 1] ? 0 : 1)
                    current[j] = min(previous[j] + 1, current[j - 1] + 1, substitution)
                }
            }
            swap(&previous, &current)
        }
        return Double(previous[hyp.count]) / Double(ref.count)
    }

    static func normalizedWords(_ text: String) -> [String] {
        var cleaned = ""
        for character in text.lowercased() {
            cleaned.append(character.isLetter || character.isNumber || character == "'" ? character : " ")
        }
        return cleaned.split(whereSeparator: { $0 == " " }).map(String.init)
    }

    static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}

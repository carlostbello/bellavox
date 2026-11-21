import Foundation
import FoundationModels
import LVCore
import Synchronization

/// Narrow seam around Foundation Models so the cleaner's control flow is testable headless.
protocol LanguageModelClient: Sendable {
    func availability() async -> CleanupAvailability
    /// One stateless generation. Implementations create a fresh session per call.
    func respond(prompt: String, instructions: String, maximumResponseTokens: Int) async throws -> String
}

/// Production client over `SystemLanguageModel`.
///
/// API notes for the compile reviewer (macOS 26 SDK, confirm on the runner):
/// - `SystemLanguageModel.default.availability` is `.available` or `.unavailable(reason)`;
///   reasons include `.deviceNotEligible`, `.appleIntelligenceNotEnabled`, `.modelNotReady`.
///   Matched with `if case` so a non-frozen enum or added cases cannot break the build.
/// - `LanguageModelSession(instructions: String)` (String overload of `instructions:`).
/// - `session.respond(to: String, options: GenerationOptions)` returns `Response<String>`
///   whose `.content` is the text.
/// - `GenerationOptions(samplingMode: .greedy, maximumResponseTokens:)` (temperature defaulted).
struct SystemLanguageModelClient: LanguageModelClient {
    func availability() async -> CleanupAvailability {
        let availability = SystemLanguageModel.default.availability
        if case .available = availability { return .available }
        if case .unavailable(let reason) = availability {
            // Enum case name only (e.g. "appleIntelligenceNotEnabled"): non-sensitive.
            return .unavailable(reason: String(describing: reason))
        }
        return .unavailable(reason: "unknown")
    }

    func respond(prompt: String, instructions: String, maximumResponseTokens: Int) async throws -> String {
        // Fresh session per request: no transcript or context carries between dictations.
        let session = LanguageModelSession(instructions: instructions)
        let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: maximumResponseTokens)
        let response = try await session.respond(to: prompt, options: options)
        return response.content
    }
}

/// One-shot rendezvous: the first `offer` wins, later offers are ignored. Exactly one awaiter.
final class FirstOutcome: Sendable {
    private enum State {
        case pending
        case waiting(CheckedContinuation<FoundationModelsCleaner.RaceOutcome, Never>)
        case finished(FoundationModelsCleaner.RaceOutcome)
        case delivered
    }

    private let state = Mutex<State>(.pending)

    func offer(_ outcome: FoundationModelsCleaner.RaceOutcome) {
        let continuation: CheckedContinuation<FoundationModelsCleaner.RaceOutcome, Never>? = state.withLock { s in
            switch s {
            case .pending:
                s = .finished(outcome)
                return nil
            case .waiting(let c):
                s = .delivered
                return c
            case .finished, .delivered:
                return nil
            }
        }
        continuation?.resume(returning: outcome)
    }

    func value() async -> FoundationModelsCleaner.RaceOutcome {
        await withCheckedContinuation { (c: CheckedContinuation<FoundationModelsCleaner.RaceOutcome, Never>) in
            let ready: FoundationModelsCleaner.RaceOutcome? = state.withLock { s in
                switch s {
                case .pending:
                    s = .waiting(c)
                    return nil
                case .finished(let outcome):
                    s = .delivered
                    return outcome
                case .waiting, .delivered:
                    // Misuse (second awaiter): fail closed.
                    return .failed
                }
            }
            if let ready { c.resume(returning: ready) }
        }
    }
}

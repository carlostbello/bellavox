import Foundation
import LVCore
import os

/// Owns the non-`Sendable` engines. Created on, and only ever touched from, the scheduler's
/// dedicated worker thread. Engines are created lazily through the factory and loaded on first
/// use (or prewarm). A failed load leaves the engine unloaded so the next request retries.
final class EngineHost {
    private let factory: any EngineFactory
    private let status: StatusBroadcaster
    private var asr: (any ASREngine)?
    private var diarizer: (any Diarizer)?

    /// Priority of the job currently executing; set by the worker before each job.
    var currentPriority: InferencePriority = .dictation

    init(factory: any EngineFactory, status: StatusBroadcaster) {
        self.factory = factory
        self.status = status
    }

    func transcribe(_ audio: AudioSpan, options: ASROptions, isCancelled: () -> Bool) throws -> ASRResult {
        let engine = try loadedASR()
        if isCancelled() { throw CancellationError() }
        status.publish(.busy(.asr, currentPriority))
        defer { status.publish(.ready) }
        return try engine.transcribe(audio, options: options, isCancelled: isCancelled)
    }

    func diarize(_ audio: AudioSpan, options: DiarizationOptions, progress: (Double) -> Void, isCancelled: () -> Bool) throws -> DiarizationResult {
        let engine = try loadedDiarizer()
        if isCancelled() { throw CancellationError() }
        status.publish(.busy(.diarizer, currentPriority))
        defer { status.publish(.ready) }
        return try engine.diarize(audio, options: options, progress: progress, isCancelled: isCancelled)
    }

    /// Loads the requested engines; failures are reported through status only.
    func prewarm(_ kinds: Set<ModelKind>) {
        for kind in ModelKind.allCases where kinds.contains(kind) { try? prewarmModel(kind) }
    }

    func unload(_ kind: ModelKind) {
        switch kind {
        case .asr: unloadASR()
        case .diarizer: unloadDiarizer()
        }
    }

    func prewarmModel(_ kind: ModelKind) throws {
        switch kind {
        case .asr: _ = try loadedASR()
        case .diarizer: _ = try loadedDiarizer()
        }
    }

    private func unloadASR() {
        guard let engine = asr else { return }
        engine.unload()
        asr = nil
        LVLog.inference.info("asr engine unloaded")
        if diarizer == nil { status.publish(.cold) }
    }

    /// Whether a diarizer engine is currently resident (worker thread only).
    var isDiarizerLoaded: Bool { diarizer?.isLoaded == true }

    /// Releases the diarizer (Sortformer weights are large and only meetings need them); the
    /// next diarization reloads it through the factory. Returns whether one was resident.
    @discardableResult
    func unloadDiarizer() -> Bool {
        guard let engine = diarizer else { return false }
        engine.unload()
        diarizer = nil
        LVLog.inference.info("diarizer engine unloaded")
        if asr == nil { status.publish(.cold) }
        return true
    }

    func unloadAll() {
        asr?.unload()
        diarizer?.unload()
        asr = nil
        diarizer = nil
    }

    // MARK: - Loading

    private func loadedASR() throws -> any ASREngine {
        if let engine = asr, engine.isLoaded { return engine }
        status.publish(.loading(.asr))
        do {
            // A fresh engine per load attempt: the factory re-verifies assets, so a re-imported
            // pack is picked up. The engine is cached only after `load()` succeeds.
            asr?.unload()
            asr = nil
            let engine = try factory.makeASR()
            try engine.load()
            asr = engine
            LVLog.inference.info("asr engine loaded")
            status.publish(.ready)
            return engine
        } catch {
            let modelError = Self.modelError(error, kind: .asr)
            LVLog.inference.error("asr engine load failed (exit code \(modelError.exitCode, privacy: .public))")
            status.publish(.failed(.asr, modelError))
            throw modelError
        }
    }

    private func loadedDiarizer() throws -> any Diarizer {
        if let engine = diarizer, engine.isLoaded { return engine }
        status.publish(.loading(.diarizer))
        do {
            // A fresh engine per load attempt: the factory re-verifies assets, so a re-imported
            // pack is picked up. The engine is cached only after `load()` succeeds.
            diarizer?.unload()
            diarizer = nil
            let engine = try factory.makeDiarizer()
            try engine.load()
            diarizer = engine
            LVLog.inference.info("diarizer engine loaded")
            status.publish(.ready)
            return engine
        } catch {
            let modelError = Self.modelError(error, kind: .diarizer)
            LVLog.inference.error("diarizer engine load failed (exit code \(modelError.exitCode, privacy: .public))")
            status.publish(.failed(.diarizer, modelError))
            throw modelError
        }
    }

    /// Model errors pass through unchanged; anything else becomes a content-free `loadFailed`.
    static func modelError(_ error: any Error, kind: ModelKind) -> ModelError {
        if let modelError = error as? ModelError { return modelError }
        return .loadFailed(component: kind.rawValue, reason: "engine load error \(String(describing: type(of: error)))")
    }
}

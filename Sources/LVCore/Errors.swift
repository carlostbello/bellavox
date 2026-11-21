import Foundation

public enum CaptureError: Error, Sendable, Equatable {
    case microphonePermissionDenied
    case systemAudioPermissionDenied
    case noInputDevice
    case engineStartFailed(status: Int32)
    case tapCreationFailed(status: Int32)
    case converterFailed
    case notRecording
    case jobMismatch
}

/// Model asset and engine failures. Associated strings are component ids and relative
/// asset paths only: never user content.
public enum ModelError: Error, Sendable, Equatable {
    case manifestInvalid(String)
    case notProvisioned(component: String)
    case missingFile(component: String, path: String)
    case sizeMismatch(component: String, path: String, expected: Int64, actual: Int64)
    case hashMismatch(component: String, path: String)
    case unexpectedFile(component: String, path: String)
    case unsafePath(component: String, path: String)
    case loadFailed(component: String, reason: String)
    case contractViolation(component: String, reason: String)
    case unavailable(component: String, reason: String)

    /// Stable exit code used by `lvtool` (see docs/implementation-plan.md §7).
    public var exitCode: Int32 {
        switch self {
        case .notProvisioned, .missingFile: return 3
        case .sizeMismatch, .hashMismatch: return 4
        case .unexpectedFile, .unsafePath: return 5
        case .manifestInvalid, .loadFailed, .contractViolation, .unavailable: return 6
        }
    }
}

public enum InferenceError: Error, Sendable, Equatable {
    case cancelled
    case decodeLimitExceeded(window: Int)
    case invalidModelOutput(String)
    case audioTooShort
    case schedulerShutDown
    case queueFull
}

public enum StorageError: Error, Sendable, Equatable {
    case unsupportedSchema(found: Int, expected: Int)
    case notFound(String)
    case corrupt(String)
    case ioFailure(String)
}

// Shared helpers for every lvtool subcommand (owned by agent A). Other command files should use
// these rather than defining their own, to avoid duplicate symbols in the lvtool module.

import Foundation
import LVCore
import LVModelAssets

/// Value of `--flag value` or `--flag=value`, or nil.
func argValue(_ args: [String], _ flag: String) -> String? {
    for (i, arg) in args.enumerated() {
        if arg == flag {
            let next = i + 1
            return next < args.count ? args[next] : nil
        }
        if arg.hasPrefix(flag + "=") {
            return String(arg.dropFirst(flag.count + 1))
        }
    }
    return nil
}

/// True if `flag` appears as a bare argument.
func hasFlag(_ args: [String], _ flag: String) -> Bool {
    args.contains(flag)
}

/// Arguments that are neither flags nor the values of the given value-taking flags.
func positionalArgs(_ args: [String], valueFlags: Set<String>) -> [String] {
    var result: [String] = []
    var skipNext = false
    for arg in args {
        if skipNext { skipNext = false; continue }
        if valueFlags.contains(arg) { skipNext = true; continue }
        if arg.hasPrefix("--") { continue }
        result.append(arg)
    }
    return result
}

/// Writes a line to standard error.
func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

/// Manifest location: `--manifest <path>`, else `$LV_MANIFEST`, else `./Support/ModelManifest.json`.
func resolveManifestURL(_ args: [String]) -> URL {
    if let path = argValue(args, "--manifest") { return URL(fileURLWithPath: path) }
    if let path = ProcessInfo.processInfo.environment["LV_MANIFEST"], !path.isEmpty {
        return URL(fileURLWithPath: path)
    }
    return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("Support", isDirectory: true)
        .appendingPathComponent("ModelManifest.json")
}

/// Loads the manifest (see `resolveManifestURL`) and builds a store over the default search roots.
/// lvtool is a verification tool, so candidate assets are allowed explicitly.
func loadAssetStore(_ args: [String] = ProcessInfo.processInfo.arguments) throws -> ModelAssetStore {
    let manifest = try ModelAssetStore.loadManifest(from: resolveManifestURL(args))
    return ModelAssetStore(manifest: manifest, searchRoots: ModelAssetStore.defaultSearchRoots(), allowCandidate: true)
}

/// lvtool exit code for an error: `ModelError.exitCode` for model errors, 6 otherwise.
func exitCode(for error: any Error) -> Int32 {
    if let modelError = error as? ModelError { return modelError.exitCode }
    return 6
}

/// Parses `asr` / `diarizer`.
func parseModelKind(_ value: String?) -> ModelKind? {
    guard let value else { return nil }
    return ModelKind(rawValue: value)
}

/// Human-readable, content-free description of an error.
func describe(_ error: any Error) -> String {
    if let e = error as? ModelError {
        switch e {
        case .manifestInvalid(let reason): return "manifest invalid: \(reason)"
        case .notProvisioned(let c): return "\(c): not provisioned (model missing)"
        case .missingFile(let c, let p): return "\(c): missing file \(p)"
        case .sizeMismatch(let c, let p, let expected, let actual): return "\(c): size mismatch \(p) (expected \(expected), found \(actual))"
        case .hashMismatch(let c, let p): return "\(c): SHA-256 mismatch \(p)"
        case .unexpectedFile(let c, let p): return "\(c): unexpected file \(p)"
        case .unsafePath(let c, let p): return "\(c): unsafe path \(p)"
        case .loadFailed(let c, let r): return "\(c): load failed: \(r)"
        case .contractViolation(let c, let r): return "\(c): contract violation: \(r)"
        case .unavailable(let c, let r): return "\(c): unavailable: \(r)"
        }
    }
    return String(describing: error)
}

import Foundation
import LVCore

/// Locates and verifies provisioned model components against the signed, embedded manifest.
///
/// A component lives in `<root>/<component.directory>/`. Roots are searched in order and the
/// **first root that contains the component directory is authoritative**: if that copy is bad,
/// verification fails rather than silently falling back to another copy.
///
/// Approval policy: a manifest whose `approvalStatus` is `"candidate"` is usable only when
/// `allowCandidate` is true. The default (`ModelAssetStore.defaultAllowCandidate`) is true in
/// debug builds, and in release builds only when the environment sets
/// `LV_ALLOW_CANDIDATE_ASSETS=1`. `"approved"` is always usable; any other status never is.
/// `lvtool` passes `allowCandidate: true` explicitly. The check runs in `verify`/`quickStatus`
/// (not in `init`) so constructing a store never throws.
public struct ModelAssetStore: ModelAssetProviding {
    public static let approvedStatus = "approved"
    public static let candidateStatus = "candidate"
    public static let manifestResourceName = "ModelManifest"

    public let manifest: ModelManifest
    public let searchRoots: [URL]
    public let allowCandidate: Bool

    public init(manifest: ModelManifest, searchRoots: [URL], allowCandidate: Bool = ModelAssetStore.defaultAllowCandidate) {
        self.manifest = manifest
        self.searchRoots = searchRoots
        self.allowCandidate = allowCandidate
    }

    /// See the type documentation for the approval policy.
    public static var defaultAllowCandidate: Bool {
        #if DEBUG
        return true
        #else
        return ProcessInfo.processInfo.environment["LV_ALLOW_CANDIDATE_ASSETS"] == "1"
        #endif
    }

    // MARK: - Manifest

    /// Decodes and structurally validates a manifest (see `ManifestValidator`).
    public static func loadManifest(from url: URL) throws -> ModelManifest {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ModelError.manifestInvalid("manifest not readable")
        }
        return try decodeManifest(data)
    }

    public static func decodeManifest(_ data: Data) throws -> ModelManifest {
        let manifest: ModelManifest
        do {
            manifest = try JSONDecoder().decode(ModelManifest.self, from: data)
        } catch {
            throw ModelError.manifestInvalid("manifest does not decode")
        }
        try ManifestValidator.validate(manifest)
        return manifest
    }

    /// The manifest embedded in the signed app (`Contents/Resources/ModelManifest.json`), falling
    /// back to the path in `LV_MANIFEST` (tests, `lvtool`). Returns nil if neither exists.
    public static func bundledManifestURL() -> URL? {
        if let url = Bundle.main.url(forResource: manifestResourceName, withExtension: "json") {
            return url
        }
        if let path = ProcessInfo.processInfo.environment["LV_MANIFEST"], !path.isEmpty {
            let url = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    /// Manifest for a command-line tool (`lvtool`), in order:
    /// 1. `explicitPath` (`--manifest`), used as given;
    /// 2. `$LV_MANIFEST`, if set and non-empty, used as given;
    /// 3. the manifest bundled next to the executable when it runs from inside the app
    ///    (`LocalVoice.app/Contents/MacOS/lvtool` -> `Contents/Resources/ModelManifest.json`),
    ///    if that file exists;
    /// 4. `Support/ModelManifest.json` relative to the current directory (source checkout).
    public static func toolManifestURL(
        explicitPath: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        executableURL: URL? = Bundle.main.executableURL,
        currentDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> URL {
        if let explicitPath, !explicitPath.isEmpty { return URL(fileURLWithPath: explicitPath) }
        if let path = environment["LV_MANIFEST"], !path.isEmpty { return URL(fileURLWithPath: path) }
        if let executableURL {
            let bundled = executableURL.resolvingSymlinksInPath().deletingLastPathComponent()
                .appendingPathComponent("../Resources/\(manifestResourceName).json").standardizedFileURL
            if fileExists(bundled) { return bundled }
        }
        return currentDirectory
            .appendingPathComponent("Support", isDirectory: true)
            .appendingPathComponent("\(manifestResourceName).json")
    }

    /// `$LV_MODELS_DIR` (if set and non-empty), then `~/Library/Application Support/LocalVoice/Models`.
    public static func defaultSearchRoots() -> [URL] {
        var roots: [URL] = []
        if let env = ProcessInfo.processInfo.environment["LV_MODELS_DIR"], !env.isEmpty {
            roots.append(URL(fileURLWithPath: env, isDirectory: true))
        }
        roots.append(userModelsDirectory())
        return roots
    }

    /// `~/Library/Application Support/LocalVoice/Models`.
    public static func userModelsDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("LocalVoice", isDirectory: true).appendingPathComponent("Models", isDirectory: true)
    }

    /// Destination for explicit imports: the last search root (the user-writable one in the
    /// default configuration).
    public var importRoot: URL? { searchRoots.last }

    // MARK: - Approval

    public func checkApproval() throws {
        switch manifest.approvalStatus {
        case Self.approvedStatus:
            return
        case Self.candidateStatus where allowCandidate:
            return
        case Self.candidateStatus:
            throw ModelError.unavailable(component: manifest.assetSetId, reason: "This build only loads approved speech models. Use a debug build or launch with LV_ALLOW_CANDIDATE_ASSETS=1 to try unapproved ones.")
        default:
            throw ModelError.manifestInvalid("unknown approvalStatus \(manifest.approvalStatus)")
        }
    }

    // MARK: - Location

    public func component(_ kind: ModelKind) throws -> ModelManifest.Component {
        guard let component = manifest.component(kind) else {
            throw ModelError.manifestInvalid("manifest has no \(kind.rawValue) component")
        }
        return component
    }

    /// The first `<root>/<directory>` entry that exists (whatever its type), or nil.
    public func locate(_ component: ModelManifest.Component) -> URL? {
        for root in searchRoots {
            let candidate = root.appendingPathComponent(component.directory, isDirectory: true)
            if ComponentVerifier.entryType(atPath: candidate.path) != .missing { return candidate }
        }
        return nil
    }

    // MARK: - ModelAssetProviding

    public func verify(_ kind: ModelKind) throws -> VerifiedComponent {
        try verify(kind, useReceipt: true)
    }

    public func verify(_ kind: ModelKind, useReceipt: Bool) throws -> VerifiedComponent {
        try checkApproval()
        let component = try self.component(kind)
        guard let directory = locate(component) else {
            throw ModelError.notProvisioned(component: component.id)
        }
        try ComponentVerifier.verify(directory, component: component, useReceipt: useReceipt)
        return VerifiedComponent(assetSetId: manifest.assetSetId, component: component, directory: directory)
    }

    public func quickStatus(_ kind: ModelKind) -> ModelAssetStatus {
        do {
            try checkApproval()
            let component = try self.component(kind)
            guard let directory = locate(component) else { return .notProvisioned }
            try ComponentVerifier.quickCheck(directory, component: component)
            return .ready
        } catch let error as ModelError {
            if case .notProvisioned = error { return .notProvisioned }
            return .invalid(error)
        } catch {
            return .invalid(.unavailable(component: kind.rawValue, reason: "unexpected error"))
        }
    }
}

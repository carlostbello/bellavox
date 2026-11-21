import Foundation
import LVCore

/// Structural validation of a `ModelManifest`. Pure: no file system access.
///
/// Rules (docs/implementation-plan.md §1.12, docs/plan-inputs/astra.md "Asset manifest"):
/// - `schemaVersion` equals `ModelManifest.supportedSchemaVersion`.
/// - `platform.architecture` is `arm64`.
/// - At least one component; component ids and kinds are unique.
/// - `directory` is one safe path component (no `/`, `.`, `..`, leading dot, NUL or backslash).
/// - Every file path is relative, made of safe components, unique after case folding
///   (APFS is case-insensitive by default), and its SHA-256 is 64 lowercase hex characters.
/// - A file path must not also be the parent directory of another listed file.
public enum ManifestValidator {
    public static let supportedArchitecture = "arm64"

    public static func validate(_ manifest: ModelManifest) throws {
        guard manifest.schemaVersion == ModelManifest.supportedSchemaVersion else {
            throw ModelError.manifestInvalid("unsupported schemaVersion \(manifest.schemaVersion), expected \(ModelManifest.supportedSchemaVersion)")
        }
        guard manifest.platform.architecture == supportedArchitecture else {
            throw ModelError.manifestInvalid("unsupported architecture \(manifest.platform.architecture)")
        }
        guard !manifest.assetSetId.isEmpty else {
            throw ModelError.manifestInvalid("empty assetSetId")
        }
        guard !manifest.components.isEmpty else {
            throw ModelError.manifestInvalid("no components")
        }
        var ids = Set<String>()
        var kinds = Set<ModelKind>()
        var directories = Set<String>()
        for component in manifest.components {
            guard !component.id.isEmpty, ids.insert(component.id).inserted else {
                throw ModelError.manifestInvalid("duplicate or empty component id \(component.id)")
            }
            guard kinds.insert(component.kind).inserted else {
                throw ModelError.manifestInvalid("duplicate component kind \(component.kind.rawValue)")
            }
            guard isSafeComponent(component.directory) else {
                throw ModelError.unsafePath(component: component.id, path: component.directory)
            }
            guard directories.insert(component.directory.lowercased()).inserted else {
                throw ModelError.manifestInvalid("duplicate component directory \(component.directory)")
            }
            guard !component.source.repo.isEmpty, !component.source.revision.isEmpty else {
                throw ModelError.manifestInvalid("component \(component.id) has no pinned source")
            }
            try validateFiles(component)
        }
    }

    static func validateFiles(_ component: ModelManifest.Component) throws {
        guard !component.files.isEmpty else {
            throw ModelError.manifestInvalid("component \(component.id) lists no files")
        }
        var seen = Set<String>()
        for file in component.files {
            guard isSafeRelativePath(file.path) else {
                throw ModelError.unsafePath(component: component.id, path: file.path)
            }
            let folded = normalized(file.path)
            guard seen.insert(folded).inserted else {
                throw ModelError.manifestInvalid("duplicate path \(file.path) in component \(component.id)")
            }
            guard file.bytes >= 0 else {
                throw ModelError.manifestInvalid("negative size for \(file.path)")
            }
            guard isSHA256Hex(file.sha256) else {
                throw ModelError.manifestInvalid("invalid sha256 for \(file.path)")
            }
        }
        // A listed file may not double as a directory of another listed file.
        for file in component.files {
            let folded = normalized(file.path)
            for ancestor in ancestors(of: folded) where seen.contains(ancestor) {
                throw ModelError.manifestInvalid("path \(ancestor) is both a file and a directory")
            }
        }
    }

    /// Case-folded, precomposed form used for duplicate detection.
    static func normalized(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// All proper ancestor directories of a relative path, e.g. `a/b/c` -> [`a`, `a/b`].
    static func ancestors(of path: String) -> [String] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count > 1 else { return [] }
        var result: [String] = []
        var prefix = ""
        for part in parts.dropLast() {
            prefix = prefix.isEmpty ? part : prefix + "/" + part
            result.append(prefix)
        }
        return result
    }

    public static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasSuffix("/") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.allSatisfy { isSafeComponent(String($0)) }
    }

    public static func isSafeComponent(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", !name.hasPrefix(".") else { return false }
        guard !name.contains("/"), !name.contains("\\"), !name.contains("\0") else { return false }
        guard name.utf8.count <= 255 else { return false }
        return true
    }

    public static func isSHA256Hex(_ s: String) -> Bool {
        guard s.utf8.count == 64 else { return false }
        return s.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0) }
    }
}

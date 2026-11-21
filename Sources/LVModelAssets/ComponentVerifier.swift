import CryptoKit
import Foundation
import LVCore

/// File-system verification of one manifest component inside one directory.
///
/// Order of checks (cheap first, nothing is hashed until everything cheap passes):
/// 1. The component directory exists and is a real directory (not a symlink).
/// 2. Tree scan: every entry under the directory must be a listed file or an ancestor
///    directory of a listed file. Symlinks and special files are `unsafePath`. Anything else,
///    **including Finder's `.DS_Store` and other hidden files**, is `unexpectedFile`. This is
///    deliberate: the pack is immutable and must contain exactly what the signed manifest lists.
/// 3. Every listed file exists (`missingFile`) and has the listed byte size (`sizeMismatch`).
/// 4. Streaming SHA-256 (CryptoKit, 4 MiB chunks) of every listed file (`hashMismatch`).
public enum ComponentVerifier {
    public static let chunkSize = 4 * 1024 * 1024

    public enum EntryType: Sendable, Equatable {
        case directory, regular, symlink, other, missing
    }

    /// `lstat`-style entry type: never follows a final symlink.
    public static func entryType(atPath path: String) -> EntryType {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let type = attrs[.type] as? FileAttributeType else {
            return .missing
        }
        switch type {
        case .typeDirectory: return .directory
        case .typeRegular: return .regular
        case .typeSymbolicLink: return .symlink
        default: return .other
        }
    }

    static func fileSize(atPath path: String) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let n = attrs[.size] as? NSNumber else { return nil }
        return n.int64Value
    }

    /// Steps 1 and 2. Throws on the first violation.
    public static func scanTree(_ directory: URL, component: ModelManifest.Component) throws {
        let id = component.id
        switch entryType(atPath: directory.path) {
        case .directory: break
        case .missing: throw ModelError.notProvisioned(component: id)
        default: throw ModelError.unsafePath(component: id, path: component.directory)
        }

        let listed = Set(component.files.map(\.path))
        var allowedDirectories = Set<String>()
        for path in listed {
            for ancestor in ManifestValidator.ancestors(of: path) { allowedDirectories.insert(ancestor) }
        }

        guard let enumerator = FileManager.default.enumerator(atPath: directory.path) else {
            throw ModelError.unavailable(component: id, reason: "cannot enumerate component directory")
        }
        // `enumerator(atPath:)` yields paths relative to the directory and does not descend into
        // symlinked directories; every entry is additionally lstat-ed here.
        var unexpected: [String] = []
        while let next = enumerator.nextObject() {
            guard let relative = next as? String else { continue }
            let full = directory.appendingPathComponent(relative).path
            switch entryType(atPath: full) {
            case .symlink:
                throw ModelError.unsafePath(component: id, path: relative)
            case .other:
                throw ModelError.unsafePath(component: id, path: relative)
            case .directory:
                if !allowedDirectories.contains(relative) { unexpected.append(relative) }
            case .regular:
                if !listed.contains(relative) { unexpected.append(relative) }
            case .missing:
                // Removed while scanning; the existence pass below reports it if it was listed.
                continue
            }
        }
        if let first = unexpected.sorted().first {
            throw ModelError.unexpectedFile(component: id, path: first)
        }
    }

    /// Step 3: existence, type and size of every listed file.
    public static func checkSizes(_ directory: URL, component: ModelManifest.Component) throws {
        for file in component.files {
            let full = directory.appendingPathComponent(file.path).path
            switch entryType(atPath: full) {
            case .regular: break
            case .missing: throw ModelError.missingFile(component: component.id, path: file.path)
            default: throw ModelError.unsafePath(component: component.id, path: file.path)
            }
            let actual = fileSize(atPath: full) ?? -1
            guard actual == file.bytes else {
                throw ModelError.sizeMismatch(component: component.id, path: file.path, expected: file.bytes, actual: actual)
            }
        }
    }

    /// Streaming SHA-256 of a file, lowercase hex. Also returns the number of bytes hashed.
    public static func sha256Hex(of url: URL) throws -> (hex: String, bytes: Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        while true {
            let chunk: Data? = try autoreleasepool { try handle.read(upToCount: chunkSize) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
            total += Int64(chunk.count)
        }
        let digest = hasher.finalize()
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return (hex, total)
    }

    /// Step 4.
    public static func checkHashes(_ directory: URL, component: ModelManifest.Component) throws {
        for file in component.files {
            let url = directory.appendingPathComponent(file.path)
            let result: (hex: String, bytes: Int64)
            do {
                result = try sha256Hex(of: url)
            } catch {
                throw ModelError.missingFile(component: component.id, path: file.path)
            }
            guard result.bytes == file.bytes else {
                throw ModelError.sizeMismatch(component: component.id, path: file.path, expected: file.bytes, actual: result.bytes)
            }
            guard result.hex == file.sha256 else {
                throw ModelError.hashMismatch(component: component.id, path: file.path)
            }
        }
    }

    /// Full verification (steps 1-4).
    public static func verify(_ directory: URL, component: ModelManifest.Component) throws {
        try scanTree(directory, component: component)
        try checkSizes(directory, component: component)
        try checkHashes(directory, component: component)
    }

    /// Cheap verification (steps 1-3). Never a substitute for `verify` before load.
    public static func quickCheck(_ directory: URL, component: ModelManifest.Component) throws {
        try scanTree(directory, component: component)
        try checkSizes(directory, component: component)
    }
}

import Darwin
import Foundation
import LVCore

/// Explicit, user-initiated local import of one model component.
///
/// Procedure:
/// 1. Resolve the source: either the component directory itself, or a folder that contains
///    `<component.directory>/`.
/// 2. Scan the source tree with the same rules as verification (symlinks, special files and
///    unlisted entries are rejected) and check sizes, before copying anything.
/// 3. Copy only the manifest-listed files into `<root>/.staging-<uuid>/<directory>/` (same
///    volume as the destination so the final step is a rename).
/// 4. Fully verify the staged copy (tree, sizes, SHA-256).
/// 5. Publish with a same-volume rename or atomic exchange with the previous copy.
/// Not handled here: keeping the previous copy alive while a running job still references it.
/// Callers should import only while no inference job is using the component.
public enum ModelImporter {
    /// Imports `kind` from `source` into `store.importRoot`, enforcing the store's approval policy.
    @discardableResult
    public static func importFolder(_ source: URL, component kind: ModelKind, into store: ModelAssetStore) throws -> VerifiedComponent {
        try store.checkApproval()
        let component = try store.component(kind)
        guard let root = store.importRoot else {
            throw ModelError.unavailable(component: component.id, reason: "no import root configured")
        }
        return try importFolder(source, component: component, into: root, assetSetId: store.manifest.assetSetId)
    }

    /// Imports `component` from `source` into `<root>/<component.directory>`.
    @discardableResult
    public static func importFolder(_ source: URL, component: ModelManifest.Component, into root: URL, assetSetId: String) throws -> VerifiedComponent {
        let fm = FileManager.default
        let id = component.id
        let sourceDirectory = resolveSource(source, component: component)

        // Validate the source before copying.
        try ComponentVerifier.scanTree(sourceDirectory, component: component)
        try ComponentVerifier.checkSizes(sourceDirectory, component: component)

        let lock = try ModelDirectoryLock(root: root)
        defer { lock.release() }
        let staging = root.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        let stagedComponent = staging.appendingPathComponent(component.directory, isDirectory: true)
        defer { try? fm.removeItem(at: staging) }

        do {
            try createPrivateDirectory(staging)
            try createPrivateDirectory(stagedComponent)
            for file in component.files {
                let from = sourceDirectory.appendingPathComponent(file.path)
                let to = stagedComponent.appendingPathComponent(file.path)
                try createPrivateDirectory(to.deletingLastPathComponent())
                try fm.copyItem(at: from, to: to)
                try? fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: to.path)
            }
        } catch let error as ModelError {
            throw error
        } catch {
            throw ModelError.unavailable(component: id, reason: "copy to staging failed")
        }

        try ComponentVerifier.verify(stagedComponent, component: component)

        let destination = root.appendingPathComponent(component.directory, isDirectory: true)
        try publish(stagedComponent, to: destination)
        return VerifiedComponent(assetSetId: assetSetId, component: component, directory: destination)
    }

    /// On replacement, one filesystem operation publishes the new directory and moves the
    /// previous entry to the staging path. A failed exchange leaves the destination intact.
    static func publish(_ staged: URL, to destination: URL) throws {
        let exists = ComponentVerifier.entryType(atPath: destination.path) != .missing
        let flags = exists ? UInt32(RENAME_SWAP) : UInt32(RENAME_EXCL)
        guard renamex_np(staged.path, destination.path, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// `source/<directory>` if it exists as a directory, else `source` itself.
    static func resolveSource(_ source: URL, component: ModelManifest.Component) -> URL {
        let nested = source.appendingPathComponent(component.directory, isDirectory: true)
        if ComponentVerifier.entryType(atPath: nested.path) == .directory { return nested }
        return source
    }

    static func createPrivateDirectory(_ url: URL) throws {
        let fm = FileManager.default
        switch ComponentVerifier.entryType(atPath: url.path) {
        case .directory:
            return
        case .missing:
            try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])
        default:
            throw ModelError.unsafePath(component: "import", path: url.lastPathComponent)
        }
    }
}

/// Shared by downloads, local imports and deletion. Keep the inode in place so every
/// cooperating process opens the same lock even after a crash or cancellation.
struct ModelDirectoryLock {
    private let descriptor: Int32

    init(root: URL) throws {
        try ModelImporter.createPrivateDirectory(root)
        let path = root.appendingPathComponent(".download.lock").path
        let fd = open(path, O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_RDWR, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw ModelError.unsafePath(component: "model storage", path: ".download.lock")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            close(fd)
            if code == .EWOULDBLOCK {
                throw ModelError.unavailable(component: "model storage", reason: "Another model download or import is in progress. Try again when it finishes.")
            }
            throw POSIXError(code)
        }
        descriptor = fd
    }

    func release() { close(descriptor) }
}

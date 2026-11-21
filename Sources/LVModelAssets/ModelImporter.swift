import Foundation
import LVCore

/// Explicit, user-initiated local import of one model component. There is no downloader.
///
/// Procedure:
/// 1. Resolve the source: either the component directory itself, or a folder that contains
///    `<component.directory>/`.
/// 2. Scan the source tree with the same rules as verification (symlinks, special files and
///    unlisted entries are rejected) and check sizes, before copying anything.
/// 3. Copy only the manifest-listed files into `<root>/.staging-<uuid>/<directory>/` (same
///    volume as the destination so the final step is a rename).
/// 4. Fully verify the staged copy (tree, sizes, SHA-256).
/// 5. Publish: move any existing `<root>/<directory>` aside to `<root>/.previous-<uuid>`, rename
///    the staged directory into place, then delete the previous copy. If the rename fails the
///    previous copy is moved back, so a valid installed copy is never lost before success.
///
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

        do {
            try createPrivateDirectory(root)
        } catch let error as ModelError {
            throw error
        } catch {
            throw ModelError.unavailable(component: id, reason: "cannot create import root")
        }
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
        let previous = root.appendingPathComponent(".previous-\(UUID().uuidString)", isDirectory: true)
        var movedPrevious = false
        if ComponentVerifier.entryType(atPath: destination.path) != .missing {
            do {
                try fm.moveItem(at: destination, to: previous)
                movedPrevious = true
            } catch {
                throw ModelError.unavailable(component: id, reason: "cannot move previous copy aside")
            }
        }
        do {
            try fm.moveItem(at: stagedComponent, to: destination)
        } catch {
            if movedPrevious { try? fm.moveItem(at: previous, to: destination) }
            throw ModelError.unavailable(component: id, reason: "cannot publish imported copy")
        }
        if movedPrevious { try? fm.removeItem(at: previous) }
        return VerifiedComponent(assetSetId: assetSetId, component: component, directory: destination)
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

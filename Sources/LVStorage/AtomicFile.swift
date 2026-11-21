import Darwin
import Foundation
import LVCore

/// Crash-safe file publication.
///
/// `write(_:to:)`: create `.<name>.tmp.<uuid>` in the destination directory (`O_EXCL`, `0600`),
/// write all bytes, `fcntl(F_FULLFSYNC)` (falling back to `fsync` where unsupported), close,
/// `rename(2)` over the destination, then `fsync` the directory. Readers see either the old or
/// the new file, never a truncated one. Directories are created `0700`.
///
/// Errors carry an operation name and `errno` only, never file contents.
public enum AtomicFile {
    public static func write(_ data: Data, to url: URL) throws {
        try write(data, to: url, beforeRename: {})
    }

    /// Test seam: `beforeRename` runs after the temp file is durable and before it is published,
    /// so tests can simulate a crash or failure mid-save.
    static func write(_ data: Data, to url: URL, beforeRename: () throws -> Void) throws {
        let directory = url.deletingLastPathComponent()
        try ensureDirectory(directory)
        let tmp = directory.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        let tmpPath = tmp.path

        let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw ioError("open") }
        var closed = false
        var published = false
        defer {
            if !closed { _ = Darwin.close(fd) }
            if !published { _ = Darwin.unlink(tmpPath) }
        }

        _ = Darwin.fchmod(fd, mode_t(0o600))
        try writeAll(fd, data)
        if Darwin.fcntl(fd, F_FULLFSYNC) != 0 {
            guard Darwin.fsync(fd) == 0 else { throw ioError("fsync") }
        }
        closed = true
        guard Darwin.close(fd) == 0 else { throw ioError("close") }
        try beforeRename()
        guard Darwin.rename(tmpPath, url.path) == 0 else { throw ioError("rename") }
        published = true
        syncDirectory(directory)
    }

    public static func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let data: Data
        do {
            data = try makeEncoder().encode(value)
        } catch {
            throw StorageError.corrupt("encode failed")
        }
        try write(data, to: url)
    }

    /// Reads and decodes JSON. Missing file -> `StorageError.notFound`; undecodable -> `.corrupt`.
    public static func readJSON<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        let data = try read(url)
        do {
            return try makeDecoder().decode(type, from: data)
        } catch {
            throw StorageError.corrupt("decode failed: \(url.lastPathComponent)")
        }
    }

    public static func read(_ url: URL) throws -> Data {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw StorageError.notFound(url.lastPathComponent)
        }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw StorageError.ioFailure("read failed: \(url.lastPathComponent)")
        }
    }

    /// Creates `url` (and parents) with `0700` if missing. Existing directories are tightened to `0700`.
    public static func ensureDirectory(_ url: URL) throws {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw StorageError.ioFailure("not a directory: \(url.lastPathComponent)") }
            _ = Darwin.chmod(url.path, mode_t(0o700))
            return
        }
        do {
            try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])
        } catch {
            throw StorageError.ioFailure("mkdir failed: \(url.lastPathComponent)")
        }
    }

    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        JSONDecoder()
    }

    // MARK: - Versioned envelopes

    /// Writes `{ "schemaVersion": n, "payload": value }`.
    public static func writeVersioned<T: Encodable>(_ value: T, schemaVersion: Int, to url: URL) throws {
        try writeJSON(VersionedEnvelope(schemaVersion: schemaVersion, payload: value), to: url)
    }

    /// Reads a `{schemaVersion, payload}` envelope. A different `schemaVersion` throws
    /// `StorageError.unsupportedSchema` before the payload is decoded.
    public static func readVersioned<T: Decodable>(_ type: T.Type, schemaVersion: Int, from url: URL) throws -> T {
        let data = try read(url)
        try checkSchema(data, expected: schemaVersion, name: url.lastPathComponent)
        do {
            return try makeDecoder().decode(VersionedEnvelope<T>.self, from: data).payload
        } catch {
            throw StorageError.corrupt("decode failed: \(url.lastPathComponent)")
        }
    }

    static func checkSchema(_ data: Data, expected: Int, name: String) throws {
        let probe: SchemaProbe
        do {
            probe = try makeDecoder().decode(SchemaProbe.self, from: data)
        } catch {
            throw StorageError.corrupt("missing schemaVersion: \(name)")
        }
        guard probe.schemaVersion == expected else {
            throw StorageError.unsupportedSchema(found: probe.schemaVersion, expected: expected)
        }
    }

    // MARK: - Internals

    private static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw ioError("write")
                }
                offset += n
            }
        }
    }

    private static func syncDirectory(_ directory: URL) {
        let dfd = Darwin.open(directory.path, O_RDONLY | O_CLOEXEC)
        guard dfd >= 0 else { return }
        _ = Darwin.fsync(dfd)
        _ = Darwin.close(dfd)
    }

    static func ioError(_ op: String) -> StorageError {
        StorageError.ioFailure("\(op) failed errno \(errno)")
    }
}

struct VersionedEnvelope<T> {
    let schemaVersion: Int
    let payload: T
}

extension VersionedEnvelope: Encodable where T: Encodable {}
extension VersionedEnvelope: Decodable where T: Decodable {}

struct SchemaProbe: Decodable {
    let schemaVersion: Int
}

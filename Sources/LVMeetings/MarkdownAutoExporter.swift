import Darwin
import Foundation
import LVCore

/// Opt-in automatic Markdown export of a meeting to a user-chosen folder (e.g. an Obsidian
/// vault), written after finalize and after edits. Exported files live outside BellaVox
/// retention and are never deleted by it.
///
/// Safety:
/// - The filename is deterministic: `YYYY-MM-DD HH-mm <title> (<short id>).md`.
/// - Every export carries a `<!-- bellavox-meeting-id: <UUID> -->` marker. An existing file is
///   replaced only when it carries this meeting's marker; any other file at that name is left
///   alone and the export moves to `…-2.md`, `…-3.md`, … so user files are never clobbered.
/// - Writes go to a temporary file in the same folder, then an atomic rename: an exclusive
///   rename for a new file (fails instead of overwriting a file that appeared meanwhile) or a
///   replacing rename for this meeting's own file. Readers never see a torn file.
public struct MarkdownAutoExporter: Sendable {
    /// Upper bound on the title part of the filename, in characters.
    public static let maxTitleCharacters = 80
    /// Upper bound on collision suffixes tried before giving up.
    public static let maxCollisionSuffix = 500
    /// Bytes read from an existing file when looking for the meeting marker.
    static let markerScanBytes = 64 * 1024

    public init() {}

    // MARK: - Filename

    public static func filename(for header: MeetingHeader, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: header.createdAt)
        let stamp = "\(pad(c.year ?? 0, 4))-\(pad(c.month ?? 0, 2))-\(pad(c.day ?? 0, 2)) \(pad(c.hour ?? 0, 2))-\(pad(c.minute ?? 0, 2))"
        return "\(stamp) \(sanitizedTitle(header.title)) (\(shortID(header.id))).md"
    }

    /// First 8 characters of the meeting UUID, lowercased.
    public static func shortID(_ id: MeetingID) -> String {
        String(id.raw.uuidString.prefix(8)).lowercased()
    }

    /// Filesystem-safe title: path separators and colons become `-`, control characters become
    /// spaces, whitespace is collapsed, leading dots are dropped (no hidden files) and the
    /// result is bounded. An empty title becomes "Meeting".
    public static func sanitizedTitle(_ title: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in title.unicodeScalars {
            switch scalar {
            case "/", ":", "\\":
                scalars.append("-")
            default:
                let category = scalar.properties.generalCategory
                if category == .control || category == .format || category == .lineSeparator || category == .paragraphSeparator {
                    scalars.append(" ")
                } else {
                    scalars.append(scalar)
                }
            }
        }
        var result = String(scalars).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        while result.hasPrefix(".") { result.removeFirst() }
        result = result.trimmingCharacters(in: .whitespaces)
        if result.count > maxTitleCharacters {
            result = String(result.prefix(maxTitleCharacters))
        }
        // Leave room in the filename for the timestamp, ID and a notes collision suffix.
        var titleBytes = 0
        result = String(result.prefix { character in
            titleBytes += String(character).utf8.count
            return titleBytes <= 180
        })
        while let last = result.last, last == " " || last == "." { result.removeLast() }
        return result.isEmpty ? "Meeting" : result
    }

    // MARK: - Markdown

    public static func idMarker(_ id: MeetingID) -> String {
        "<!-- bellavox-meeting-id: \(id.raw.uuidString) -->"
    }

    /// Rich Markdown: marker, title, metadata (meeting ID, start, end, duration, status), notes,
    /// chapters and the edited transcript (deleted rows excluded, corrected text).
    public static func markdown(_ model: MeetingDocumentModel) -> String {
        let header = model.header
        var out = TranscriptExporter.tagFrontMatter(header) + idMarker(header.id) + "\n\n"
        out += "# \(header.title)\n\n"
        out += "- Meeting ID: `\(header.id.raw.uuidString)`\n"
        out += "- Started: \(isoDate(header.createdAt))\n"
        if let ended = header.endedAt {
            out += "- Ended: \(isoDate(ended))\n"
            out += "- Duration: \(durationText(ended.timeIntervalSince(header.createdAt)))\n"
        } else if let covered = model.coveredSeconds {
            out += "- Duration: \(durationText(covered)) so far\n"
        }
        let status: String
        if model.hasTranscript {
            status = "Final"
        } else if model.isLiveDraft {
            status = model.isRecordingActive ? "Live draft (provisional, still recording)" : "Draft (provisional, not finalized)"
        } else {
            status = "No transcript yet"
        }
        out += "- Status: \(status)\n\n"

        if let notes = header.notes {
            let summary = notes.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            if !summary.isEmpty {
                out += "## Summary\n\n\(summary)\n\n"
            }
        }

        let chapters = header.chapters ?? []
        if !chapters.isEmpty {
            out += "## Chapters\n\n"
            for chapter in chapters {
                out += "- \(TranscriptExporter.clock(chapter.startSeconds)) \(chapter.title)"
                if let summary = chapter.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                    out += " — \(summary)"
                }
                out += "\n"
            }
            out += "\n"
        }

        out += "## Transcript\n\n"
        let rows = model.rows
        if rows.isEmpty {
            out += "_No transcript yet._\n"
        }
        for row in rows {
            out += "**\(row.speakerLabel)** · \(row.sourceBadge) · \(TranscriptExporter.clock(row.start))\n\n"
            out += "\(row.text)\n\n"
        }
        return out
    }

    // MARK: - Export

    /// Writes (or atomically updates) the meeting's Markdown file in `directory`, creating the
    /// folder if needed. Returns the file written.
    @discardableResult
    public static func export(_ model: MeetingDocumentModel, toDirectory directory: URL) throws -> URL {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = Data(markdown(model).utf8)
        let name = filename(for: model.header)
        let stem = String(name.dropLast(3))
        let marker = idMarker(model.header.id)

        for attempt in 1...maxCollisionSuffix {
            let candidate = directory.appendingPathComponent(collisionStem(stem, attempt: attempt) + ".md", isDirectory: false)
            let exists = fileManager.fileExists(atPath: candidate.path)
            if exists && !carriesMarker(candidate, marker: marker) { continue }
            if try publish(data, to: candidate, replacing: exists) { return candidate }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    // MARK: - User notes

    private static let notesSuffix = ".notes.md"
    private static let notesCreationLock = NSLock()

    private static func notesMarker(_ id: MeetingID) -> String {
        "<!-- bellavox-user-notes-id: \(id.raw.uuidString) -->"
    }

    /// Finds user notes by meeting ID so meeting renames never require moving the file.
    public static func userNotesURL(for id: MeetingID, in directory: URL) throws -> URL? {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        let marker = notesMarker(id)
        return names.filter { !$0.hasPrefix(".") && $0.hasSuffix(notesSuffix) }
            .sorted().lazy
            .map { directory.appendingPathComponent($0, isDirectory: false) }
            .first { carriesMarker($0, marker: marker) }
    }

    /// Explicitly creates a user-owned Markdown file or returns the existing file unchanged.
    /// If the current transcript export has a collision suffix, use its stem as the starting point.
    public static func createUserNotes(for header: MeetingHeader, in directory: URL) throws -> URL {
        notesCreationLock.lock()
        defer { notesCreationLock.unlock() }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let existing = try userNotesURL(for: header.id, in: directory) { return existing }

        let transcriptStem = String(filename(for: header).dropLast(3))
        let exportedStem = (1...maxCollisionSuffix).lazy
            .map { collisionStem(transcriptStem, attempt: $0) }
            .first { stem in
                carriesMarker(directory.appendingPathComponent(stem + ".md"), marker: idMarker(header.id))
            }
        let stem = exportedStem ?? transcriptStem
        let marker = notesMarker(header.id)
        let title = header.title.split(whereSeparator: { $0.isNewline }).joined(separator: " ")
        let data = Data("\(marker)\n\n# \(title)\n\n".utf8)

        for attempt in 1...maxCollisionSuffix {
            let name = collisionStem(stem, attempt: attempt) + notesSuffix
            let candidate = directory.appendingPathComponent(name, isDirectory: false)
            if try publish(data, to: candidate, replacing: false) { return candidate }
            if carriesMarker(candidate, marker: marker) { return candidate }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    private static func collisionStem(_ stem: String, attempt: Int) -> String {
        attempt == 1 ? stem : "\(stem)-\(attempt)"
    }

    /// Publishes a complete file, returning false when an exclusive write collides.
    private static func publish(_ data: Data, to candidate: URL, replacing: Bool) throws -> Bool {
        let temp = candidate.deletingLastPathComponent()
            .appendingPathComponent(".bellavox-\(UUID().uuidString).tmp", isDirectory: false)
        try data.write(to: temp, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temp) }
        let status: Int32 = temp.withUnsafeFileSystemRepresentation { from in
            candidate.withUnsafeFileSystemRepresentation { to in
                guard let from, let to else { return -1 }
                return replacing ? rename(from, to) : renamex_np(from, to, UInt32(RENAME_EXCL))
            }
        }
        if status == 0 { return true }
        let code = errno
        if !replacing && code == EEXIST { return false }
        throw CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)])
    }

    /// Only read regular files, without following a link or blocking on a named pipe.
    static func carriesMarker(_ url: URL, marker: String) -> Bool {
        let fd = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        }
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              let data = try? handle.read(upToCount: markerScanBytes) else { return false }
        return String(decoding: data, as: UTF8.self).split(whereSeparator: { $0.isNewline }).contains { $0 == marker }
    }

    // MARK: - Formatting

    static func pad(_ value: Int, _ width: Int) -> String {
        let s = String(value)
        return s.count >= width ? s : String(repeating: "0", count: width - s.count) + s
    }

    static func durationText(_ seconds: Double) -> String {
        let total = seconds.isFinite ? max(0, Int(seconds.rounded())) : 0
        let h = total / 3600, m = total % 3600 / 60, s = total % 60
        if h > 0 { return "\(h)h \(pad(m, 2))m \(pad(s, 2))s" }
        if m > 0 { return "\(m)m \(pad(s, 2))s" }
        return "\(s)s"
    }

    static func isoDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

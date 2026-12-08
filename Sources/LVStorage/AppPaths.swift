import Foundation
import LVCore

/// On-disk layout under `~/Library/Application Support/LocalVoice/` (directories `0700`, files `0600`):
///
/// ```
/// Config/settings.json        versioned envelope {schemaVersion, payload: AppSettings}
/// Config/dictionary.json      versioned envelope {schemaVersion, payload: [DictionaryEntry]}
/// History/history.json        versioned envelope {schemaVersion, items: [DictationEntry]}
/// History/Recordings/<id>.caf  optional retained dictation audio
/// Meetings/<id>/meeting.json  versioned envelope {schemaVersion, payload: MeetingHeader}
///                             (includes calendar context, generated notes and chapters)
/// Meetings/<id>/tracks/<source>.caf           16 kHz mono Int16 LPCM CAF
/// Meetings/<id>/derived/<runID>/transcript.json
/// Meetings/<id>/current       text file holding the published runID (replaced atomically)
/// Meetings/<id>/edits.json    versioned envelope {schemaVersion, payload: MeetingEdits}
/// Meetings/<id>/rolling.json  versioned envelope {schemaVersion, payload: RollingTranscript}
///                             (live draft while recording; superseded once `current` exists)
/// Meetings/<id>/active.lock   empty advisory `flock` file; held `LOCK_EX` while recording
/// Models/<component directory>/...            see LVModelAssets
/// ```
public struct AppPaths: Sendable, Equatable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// `~/Library/Application Support/LocalVoice`.
    public static var `default`: AppPaths {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return AppPaths(root: base.appendingPathComponent("LocalVoice", isDirectory: true))
    }

    public var configDirectory: URL { root.appendingPathComponent("Config", isDirectory: true) }
    public var historyDirectory: URL { root.appendingPathComponent("History", isDirectory: true) }
    public var meetingsDirectory: URL { root.appendingPathComponent("Meetings", isDirectory: true) }
    public var modelsDirectory: URL { root.appendingPathComponent("Models", isDirectory: true) }

    public var settingsFile: URL { configDirectory.appendingPathComponent("settings.json") }
    public var dictionaryFile: URL { configDirectory.appendingPathComponent("dictionary.json") }
    public var dictationRecordingsDirectory: URL { historyDirectory.appendingPathComponent("Recordings", isDirectory: true) }

    public func dictationRecordingFile(_ id: UUID) -> URL {
        dictationRecordingsDirectory.appendingPathComponent(id.uuidString).appendingPathExtension("caf")
    }

    public var historyFile: URL { historyDirectory.appendingPathComponent("history.json") }

    public func meetingDirectory(_ id: MeetingID) -> URL {
        meetingsDirectory.appendingPathComponent(id.raw.uuidString, isDirectory: true)
    }
    public func meetingHeaderFile(_ id: MeetingID) -> URL {
        meetingDirectory(id).appendingPathComponent("meeting.json")
    }
    public func tracksDirectory(_ id: MeetingID) -> URL {
        meetingDirectory(id).appendingPathComponent("tracks", isDirectory: true)
    }
    public func trackFile(_ id: MeetingID, source: CaptureSourceID) -> URL {
        tracksDirectory(id).appendingPathComponent("\(source.rawValue).caf")
    }
    public func derivedDirectory(_ id: MeetingID) -> URL {
        meetingDirectory(id).appendingPathComponent("derived", isDirectory: true)
    }
    public func derivedRunDirectory(_ id: MeetingID, runID: UUID) -> URL {
        derivedDirectory(id).appendingPathComponent(runID.uuidString, isDirectory: true)
    }
    public func currentPointerFile(_ id: MeetingID) -> URL {
        meetingDirectory(id).appendingPathComponent("current")
    }
    public func editsFile(_ id: MeetingID) -> URL {
        meetingDirectory(id).appendingPathComponent("edits.json")
    }
    /// Live rolling transcript draft, replaced atomically on every publish.
    public func rollingFile(_ id: MeetingID) -> URL {
        meetingDirectory(id).appendingPathComponent("rolling.json")
    }
    /// Advisory lock file held exclusively (`flock`) by the process recording the meeting.
    public func activeLockFile(_ id: MeetingID) -> URL {
        meetingDirectory(id).appendingPathComponent("active.lock")
    }

    /// Creates the root and the top-level directories with `0700`.
    public func prepare() throws {
        for dir in [root, configDirectory, historyDirectory, meetingsDirectory, modelsDirectory] {
            try AtomicFile.ensureDirectory(dir)
        }
    }
}

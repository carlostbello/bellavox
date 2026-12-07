import Foundation
import LVCore

/// One process currently holding microphone input, as reported by `ActiveMicrophoneProbing`.
public struct MicrophoneProcess: Sendable, Equatable {
    public var pid: Int32
    public var bundleID: String?
    /// Active tab URL, when the caller can supply it (browsers only). Optional: without it a
    /// browser is treated as generic mic use and needs the longer stability window.
    public var browserURL: URL?
    public init(pid: Int32, bundleID: String?, browserURL: URL? = nil) {
        self.pid = pid
        self.bundleID = bundleID
        self.browserURL = browserURL
    }
}

/// How a mic-holding process was recognised.
public enum CallSourceKind: String, Sendable, Codable, Equatable, Comparable {
    /// Browser with no recognised call URL.
    case genericBrowser
    /// Browser on a recognised call site.
    case knownSite
    /// Desktop call app.
    case knownApp

    private var rank: Int {
        switch self {
        case .genericBrowser: return 0
        case .knownSite: return 1
        case .knownApp: return 2
        }
    }

    public static func < (a: CallSourceKind, b: CallSourceKind) -> Bool { a.rank < b.rank }
}

/// A recognised call: the app identity (normalised bundle ID) plus provider when known.
public struct CallDetection: Sendable, Equatable {
    /// Normalised (lowercased, helper suffix folded) bundle ID. The identity used for snoozing.
    public var appID: String
    public var provider: CallProvider?
    public var kind: CallSourceKind
    /// Monotonic seconds when stable mic use began.
    public var startedAt: Double
    /// Monotonic seconds when the stability window was satisfied.
    public var detectedAt: Double
    public init(appID: String, provider: CallProvider?, kind: CallSourceKind, startedAt: Double, detectedAt: Double) {
        self.appID = appID
        self.provider = provider
        self.kind = kind
        self.startedAt = startedAt
        self.detectedAt = detectedAt
    }
}

public enum CallDetectorEvent: Sendable, Equatable {
    case callDetected(CallDetection)
    /// `lastHeldAt` is the last observation at which the app still held the microphone.
    case callEnded(CallDetection, lastHeldAt: Double)
}

/// Known call apps and browsers, keyed by bundle ID.
public enum CallAppCatalog {
    /// Desktop call apps (lowercased bundle ID -> provider). Helper processes such as
    /// `com.microsoft.teams2.helper` fold onto their parent via prefix matching.
    public static let apps: [String: CallProvider] = [
        "us.zoom.xos": .zoom,
        "us.zoom.zoomclips": .zoom,
        "com.microsoft.teams": .microsoftTeams,
        "com.microsoft.teams2": .microsoftTeams,
        "com.tinyspeck.slackmacgap": .slack,
        "com.apple.facetime": .faceTime,
        "com.apple.avconferenced": .faceTime,
        "com.apple.mobilephone": .faceTime,
        "com.hnc.discord": .discord,
        "com.hnc.discordptb": .discord,
        "com.hnc.discordcanary": .discord,
        "cisco-systems.spark": .webex,
        "com.webex.meetingmanager": .webex,
        "com.cisco.webexmeetingsapp": .webex,
        "net.whatsapp.whatsapp": .whatsApp,
        "desktop.whatsapp": .whatsApp,
        "app.tuple.app": .tuple,
        "co.teamport.around": .around,
        "com.skype.skype": .skype,
        "com.logmein.gotomeeting": .goToMeeting,
        "com.logmein.goto": .goToMeeting,
        "com.amazon.amazon-chime": .amazonChime,
        "org.whispersystems.signal-desktop": .signal,
        "ru.keepcoder.telegram": .telegram,
        "org.telegram.desktop": .telegram,
    ]

    /// Browsers (lowercased bundle ID). Channel builds and helpers fold via prefix matching
    /// (`com.google.chrome.canary`, `com.google.chrome.helper`).
    public static let browsers: Set<String> = [
        "com.apple.safari",
        "com.apple.safaritechnologypreview",
        // Safari's capture runs in shared WebKit processes.
        "com.apple.webkit.gpu",
        "com.apple.webkit.webcontent",
        "com.google.chrome",
        "org.chromium.chromium",
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly",
        "com.microsoft.edgemac",
        "com.brave.browser",
        "company.thebrowser.browser",
        "company.thebrowser.dia",
        "com.vivaldi.vivaldi",
        "com.operasoftware.opera",
        "app.zen-browser.zen",
        "com.kagi.kagimacos",
    ]

    public enum Match: Sendable, Equatable {
        case app(id: String, provider: CallProvider)
        case browser(id: String)
    }

    /// Classifies a bundle ID. Unknown, non-browser apps return nil and are ignored.
    public static func match(bundleID: String) -> Match? {
        let id = bundleID.lowercased()
        if let key = familyKey(id, in: apps.keys), let provider = apps[key] { return .app(id: key, provider: provider) }
        if let key = familyKey(id, in: browsers) { return .browser(id: key) }
        return nil
    }

    /// Longest catalog key equal to `id` or a dotted prefix of it.
    private static func familyKey<S: Sequence<String>>(_ id: String, in keys: S) -> String? {
        var best: String?
        for key in keys where id == key || id.hasPrefix(key + ".") {
            if key.count > (best?.count ?? -1) { best = key }
        }
        return best
    }
}

/// Deterministic call auto-detection over periodic microphone-activity observations.
///
/// Pure value: no clocks, no I/O. Feed `observe(_:at:)` the processes holding mic input with a
/// monotonic timestamp (seconds); it returns the events that observation produced.
///
/// Rules (per app identity):
/// - Stability: a known call app or call site must hold the mic for `knownStability` (2 s);
///   a browser on an unrecognised page needs `genericBrowserStability` (20 s).
/// - Dropout grace: an observed absence shorter than or equal to `dropoutGrace` (2 s) does not
///   reset the stability timer. Absence must be observed: sparse sampling alone never resets.
/// - Call ended: a detected app remains present while it has mic input or eligible playback.
///   After `callEndedAfter` (3 s) of observed absence it emits `.callEnded`.
/// - Snooze: `snooze(appID:)` suppresses that app until it has been off the mic for
///   `snoozeResetAfter` (60 s).
/// - Sleep / stall guard: an observation gap above `maximumObservationGap` (10 s), or time going
///   backwards, discards in-progress accumulation and does not count the gap as absence, so a
///   wake from sleep neither triggers nor ends a call by itself.
public struct CallDetector: Sendable {
    public struct Configuration: Sendable, Equatable {
        public var knownStability: Double
        public var genericBrowserStability: Double
        public var dropoutGrace: Double
        public var callEndedAfter: Double
        public var snoozeResetAfter: Double
        public var maximumObservationGap: Double
        /// Lowercased bundle IDs never treated as calls (this app).
        public var excludedBundleIDs: Set<String>
        public init(knownStability: Double = 2.0, genericBrowserStability: Double = 20.0, dropoutGrace: Double = 2.0, callEndedAfter: Double = 3.0, snoozeResetAfter: Double = 60.0, maximumObservationGap: Double = 10.0, excludedBundleIDs: Set<String> = ["app.localvoice.localvoice"]) {
            self.knownStability = knownStability
            self.genericBrowserStability = genericBrowserStability
            self.dropoutGrace = dropoutGrace
            self.callEndedAfter = callEndedAfter
            self.snoozeResetAfter = snoozeResetAfter
            self.maximumObservationGap = maximumObservationGap
            self.excludedBundleIDs = Set(excludedBundleIDs.map { $0.lowercased() })
        }

        func stability(for kind: CallSourceKind) -> Double {
            kind == .genericBrowser ? genericBrowserStability : knownStability
        }
    }

    enum Phase: Sendable, Equatable {
        case accumulating(since: Double)
        case active(CallDetection)
        case snoozed
    }

    struct Candidate: Sendable, Equatable {
        var phase: Phase
        /// Last observation at which the app was present (input or eligible playback).
        var lastSeen: Double
        var lastHeld: Double
        var provider: CallProvider?
        var kind: CallSourceKind
    }

    public let configuration: Configuration
    private(set) var candidates: [String: Candidate] = [:]
    private(set) var lastObservation: Double?

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// Calls currently detected and not yet ended, ordered by app ID.
    public var activeCalls: [CallDetection] {
        candidates.keys.sorted().compactMap { key in
            if case .active(let detection) = candidates[key]?.phase { return detection }
            return nil
        }
    }

    public func isSnoozed(appID: String) -> Bool {
        candidates[appID.lowercased()]?.phase == .snoozed
    }

    /// Dismiss / snooze: the app stays suppressed (no `.callDetected`, no `.callEnded`) until it
    /// has been off the mic for `snoozeResetAfter`.
    public mutating func snooze(appID: String) {
        let key = appID.lowercased()
        if var candidate = candidates[key] {
            candidate.phase = .snoozed
            candidates[key] = candidate
        } else {
            candidates[key] = Candidate(phase: .snoozed, lastSeen: lastObservation ?? 0, lastHeld: lastObservation ?? 0, provider: nil, kind: .knownApp)
        }
    }

    public mutating func reset() {
        candidates.removeAll()
        lastObservation = nil
    }

    /// Feeds one observation. `time` is monotonic seconds.
    /// Hex src/meeting/watcher/call_end.rs. Playback keeps an already-observed call present,
    /// and a failed input probe supplies no evidence that a call ended.
    public mutating func observe(_ processes: [MicrophoneProcess], at time: Double, playback: Set<String> = [],
                                 inputAvailable: Bool = true, sessionLocked: Bool = false) -> [CallDetectorEvent] {
        if !inputAvailable {
            rebaseAfterStall(at: time)
            lastObservation = time
            return []
        }
        if let last = lastObservation, time - last > configuration.maximumObservationGap || time < last {
            rebaseAfterStall(at: time)
        }
        lastObservation = time

        let held = classify(processes)
        var events: [CallDetectorEvent] = []

        // Absent candidates: dropout, end, snooze expiry.
        for key in candidates.keys.sorted() where held[key] == nil {
            guard let candidate = candidates[key] else { continue }
            let absentFor = time - candidate.lastSeen
            switch candidate.phase {
            case .accumulating:
                if absentFor > configuration.dropoutGrace { candidates[key] = nil }
            case .active(let detection):
                if playback.contains(key), !(sessionLocked && detection.kind != .knownApp) {
                    candidates[key]?.lastSeen = time
                } else if absentFor >= configuration.callEndedAfter {
                    events.append(.callEnded(detection, lastHeldAt: candidate.lastHeld))
                    candidates[key] = nil
                }
            case .snoozed:
                if absentFor >= configuration.snoozeResetAfter { candidates[key] = nil }
            }
        }

        // Present candidates: start, extend, trigger.
        for key in held.keys.sorted() {
            guard let observed = held[key] else { continue }
            guard var candidate = candidates[key] else {
                candidates[key] = Candidate(phase: .accumulating(since: time), lastSeen: time, lastHeld: time, provider: observed.provider, kind: observed.kind)
                if configuration.stability(for: observed.kind) <= 0 {
                    events.append(contentsOf: trigger(key, at: time))
                }
                continue
            }
            candidate.lastSeen = time
            candidate.lastHeld = time
            if case .accumulating(let since) = candidate.phase {
                // Latest classification wins (a browser can move onto, or off, a call page).
                candidate.provider = observed.provider
                candidate.kind = observed.kind
                candidates[key] = candidate
                if time - since >= configuration.stability(for: observed.kind) {
                    events.append(contentsOf: trigger(key, at: time))
                }
            } else {
                candidates[key] = candidate
            }
        }
        return events
    }

    private mutating func trigger(_ key: String, at time: Double) -> [CallDetectorEvent] {
        guard var candidate = candidates[key], case .accumulating(let since) = candidate.phase else { return [] }
        let detection = CallDetection(appID: key, provider: candidate.provider, kind: candidate.kind, startedAt: since, detectedAt: time)
        candidate.phase = .active(detection)
        candidates[key] = candidate
        return [.callDetected(detection)]
    }

    private mutating func rebaseAfterStall(at time: Double) {
        for key in candidates.keys.sorted() {
            guard var candidate = candidates[key] else { continue }
            switch candidate.phase {
            case .accumulating:
                // Accumulation across a sleep or stall is not evidence of a call.
                candidates[key] = nil
            case .active, .snoozed:
                // The gap is not observed absence: restart the absence clocks now.
                candidate.lastSeen = time
                candidates[key] = candidate
            }
        }
    }

    struct Observed: Equatable {
        var provider: CallProvider?
        var kind: CallSourceKind
    }

    /// Normalised app ID -> best classification across that app's processes.
    func classify(_ processes: [MicrophoneProcess]) -> [String: Observed] {
        var result: [String: Observed] = [:]
        for process in processes {
            guard let bundleID = process.bundleID, !bundleID.isEmpty else { continue }
            if configuration.excludedBundleIDs.contains(bundleID.lowercased()) { continue }
            let key: String
            let observed: Observed
            switch CallAppCatalog.match(bundleID: bundleID) {
            case .none:
                continue
            case .app(let id, let provider):
                key = id
                observed = Observed(provider: provider, kind: .knownApp)
            case .browser(let id):
                key = id
                if let url = process.browserURL, let provider = CallLinkParser.provider(for: url) {
                    observed = Observed(provider: provider, kind: .knownSite)
                } else {
                    observed = Observed(provider: nil, kind: .genericBrowser)
                }
            }
            if let existing = result[key], existing.kind >= observed.kind { continue }
            result[key] = observed
        }
        return result
    }
}

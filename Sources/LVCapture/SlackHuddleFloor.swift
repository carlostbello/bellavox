import AppKit
import ApplicationServices
import LVCore

/// Confirmed remote switches from Hex src/meeting/speakers/watch.rs.
struct RemoteFloorTracker {
    private struct Candidate {
        let id: String
        let first: HostTime
        var last: HostTime
    }
    private var confirmed: String?
    private var candidate: Candidate?

    mutating func observe(_ holder: String?, at now: HostTime) -> HostTime? {
        guard let holder, holder != confirmed else {
            candidate = nil
            return nil
        }
        guard var current = candidate, current.id == holder, now >= current.last,
              now.seconds(since: current.last) <= 2 else {
            candidate = Candidate(id: holder, first: now, last: now)
            return nil
        }
        current.last = now
        candidate = current
        guard now.seconds(since: current.first) >= 0.8 else { return nil }
        let switched = confirmed != nil
        confirmed = holder
        candidate = nil
        return switched ? current.first : nil
    }
}

/// Hex src/meeting/speakers/slack.rs. Scan only an active Slack huddle during
/// recording. The participant identifiers stay in memory; capture gets timestamps.
enum SlackHuddleFloor {
    private static let bundle = "com.tinyspeck.slackmacgap"
    private static let tileClass = "p-huddle_peer_tile"
    private static let speakingClass = "p-huddle_peer_tile__overlay--active_speaker"
    private static let tilePrefix = "huddle-grid-gridcell-"
    private static let localPrefix = "huddle-grid-gridcell-self_"

    static func monitor(scope: SystemAudioScope, clock: any HostClock, sink: MeetingEventSink) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            guard AXIsProcessTrusted() else { return }
            let probe = ActiveMicrophoneProbe()
            var pid: pid_t?
            var application: AXUIElement?
            var tracker = RemoteFloorTracker()
            while !Task.isCancelled {
                let activity = probe.callActivity()
                let inputs = activity?.inputs.filter { $0.bundleID == bundle } ?? []
                let included: Bool
                if case .processes(let pids) = scope {
                    included = inputs.contains { pids.contains($0.pid) }
                } else {
                    included = true
                }
                let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
                let nextPID = included && !inputs.isEmpty && activity?.sessionLocked == false && running.count == 1
                    ? running.first?.processIdentifier : nil
                if nextPID != pid {
                    pid = nextPID
                    application = nil
                    tracker = RemoteFloorTracker()
                    if let pid {
                        let element = AXUIElementCreateApplication(pid)
                        AXUIElementSetMessagingTimeout(element, 0.1)
                        AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                        application = element
                    }
                }
                let now = clock.now()
                let holder = application.flatMap { remoteHolder($0, deadline: .now + .milliseconds(600)) }
                if let switchAt = tracker.observe(holder, at: now), !Task.isCancelled {
                    sink.yield(SourcedCaptureEvent(source: .systemAudio, event: .remoteFloorHandoff(switchAt)))
                }
                try? await Task.sleep(for: nextPID == nil ? .seconds(2) : .milliseconds(500))
            }
        }
    }

    private static func remoteHolder(_ app: AXUIElement, deadline: ContinuousClock.Instant) -> String? {
        let windows: [AXUIElement] = attribute(app, kAXWindowsAttribute) ?? []
        var callWindows = 0
        var remote = Set<String>()
        for window in windows {
            var foundTile = false
            var elements = [window]
            while let element = elements.popLast() {
                guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
                if hasClass(element, tileClass) {
                    foundTile = true
                    if speaks(element, deadline: deadline) {
                        guard let id: String = attribute(element, "AXDOMIdentifier"), !id.isEmpty else { return nil }
                        if !id.hasPrefix(localPrefix) {
                            let user = id.hasPrefix(tilePrefix) ? id.split(separator: "_").last.map(String.init) ?? id : id
                            remote.insert(user)
                        }
                    }
                } else {
                    elements += children(element)
                }
            }
            if foundTile { callWindows += 1 }
            if callWindows > 1 { return nil }
        }
        guard ContinuousClock.now < deadline, callWindows == 1, remote.count == 1 else { return nil }
        return remote.first
    }

    private static func speaks(_ tile: AXUIElement, deadline: ContinuousClock.Instant) -> Bool {
        var elements = [tile]
        while let element = elements.popLast(), !Task.isCancelled, ContinuousClock.now < deadline {
            if hasClass(element, speakingClass) { return true }
            elements += children(element)
        }
        return false
    }

    private static func hasClass(_ element: AXUIElement, _ name: String) -> Bool {
        let classes: [String] = attribute(element, "AXDOMClassList") ?? []
        return classes.contains(name)
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        attribute(element, kAXChildrenAttribute) ?? []
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }
}

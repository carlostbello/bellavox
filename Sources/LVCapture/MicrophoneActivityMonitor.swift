import AppKit
import CoreAudio
import CoreGraphics
import Darwin
import Foundation
import LVCore
import Synchronization

/// Lists processes currently running microphone input.
public protocol ActiveMicrophoneProbing: Sendable {
    func activeInputProcesses() -> [MicrophoneProcess]
    func callActivity() -> CallAudioActivity?
}

extension ActiveMicrophoneProbing {
    public func callActivity() -> CallAudioActivity? { CallAudioActivity(inputs: activeInputProcesses()) }
}

public struct CallAudioActivity: Sendable {
    public var inputs: [MicrophoneProcess]
    public var playback: Set<String>
    public var sessionLocked: Bool

    public init(inputs: [MicrophoneProcess], playback: Set<String> = [], sessionLocked: Bool = false) {
        self.inputs = inputs
        self.playback = playback
        self.sessionLocked = sessionLocked
    }
}

/// Core Audio process-object probe (macOS 14.2+ HAL API). Reads
/// `kAudioHardwarePropertyProcessObjectList`, then per process `kAudioProcessPropertyIsRunningInput`,
/// `kAudioProcessPropertyPID` and `kAudioProcessPropertyBundleID`. This is HAL metadata only: it
/// needs no microphone, screen recording or accessibility permission and reads no audio.
public struct ActiveMicrophoneProbe: ActiveMicrophoneProbing {
    public init() {}

    private static let callHost = Mutex<String?>(nil)
    private static let sharedCallDaemon = "com.apple.avconferenced"
    private static let faceTime = "com.apple.FaceTime"
    private static let phone = "com.apple.mobilephone"

    public func activeInputProcesses() -> [MicrophoneProcess] { callActivity()?.inputs ?? [] }

    // Hex src/microphone_activity.rs. Resolve input and output to the same application.
    public func callActivity() -> CallAudioActivity? {
        guard let objects = Self.processObjects() else { return nil }
        var activity = CallAudioActivity(inputs: [])
        var sharedCallActive = false
        for object in objects {
            let input = Self.uint32(object, kAudioProcessPropertyIsRunningInput)
            let output = Self.uint32(object, kAudioProcessPropertyIsRunningOutput)
            guard let pid = Self.pid(object), pid > 0, pid != getpid() else { continue }
            let bundle = Self.string(object, kAudioProcessPropertyBundleID)
            guard input == 1 || output == 1 || bundle == Self.sharedCallDaemon else { continue }
            let bundleID: String?
            if bundle == Self.sharedCallDaemon {
                sharedCallActive = sharedCallActive || input != 0 || output != 0
                bundleID = Self.sharedHost()
            } else if let bundle, CallAppCatalog.match(bundleID: bundle) != nil {
                bundleID = bundle
            } else {
                bundleID = Self.callOwner(of: pid, applicationID: { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier },
                                          parentPID: Self.parentPID)
            }
            if input == 1 { activity.inputs.append(MicrophoneProcess(pid: pid, bundleID: bundleID)) }
            if output == 1, let bundleID {
                switch CallAppCatalog.match(bundleID: bundleID) {
                case .app(let id, _), .browser(let id): activity.playback.insert(id)
                case nil: break
                }
            }
        }
        if !sharedCallActive { Self.callHost.withLock { $0 = nil } }
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        activity.sessionLocked = session?["CGSSessionScreenIsLocked"] as? Bool ?? false
        return activity
    }

    private static func sharedHost() -> String {
        callHost.withLock { host in
            if let current = host, !NSRunningApplication.runningApplications(withBundleIdentifier: current).isEmpty {
                return current
            }
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            let current = front == phone ? phone : faceTime
            host = current
            return current
        }
    }

    /// Walks a short process lineage to resolve browser and desktop call helpers.
    static func callOwner(of pid: pid_t, applicationID: (pid_t) -> String?, parentPID: (pid_t) -> pid_t?) -> String? {
        var current = pid
        var visited: Set<pid_t> = []
        for _ in 0..<8 {
            guard current > 1, visited.insert(current).inserted else { return nil }
            if let bundleID = applicationID(current) {
                switch CallAppCatalog.match(bundleID: bundleID) {
                case .app(let id, _), .browser(let id): return id
                case nil: return nil
                }
            }
            guard let parent = parentPID(current) else { return nil }
            current = parent
        }
        return nil
    }

    static func parentPID(_ pid: pid_t) -> pid_t? {
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size,
              info.pbsi_pid == UInt32(exactly: pid) else { return nil }
        return pid_t(exactly: info.pbsi_ppid)
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    static func processObjects() -> [AudioObjectID]? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        guard size >= MemoryLayout<AudioObjectID>.size else { return [] }
        var objects = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: Int(size) / MemoryLayout<AudioObjectID>.size)
        let status = objects.withUnsafeMutableBytes { buffer in
            AudioObjectGetPropertyData(system, &address, 0, nil, &size, buffer.baseAddress!)
        }
        guard status == noErr else { return nil }
        // The list can shrink between the size and data calls.
        return Array(objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, UnsafeMutableRawPointer(ptr))
        }
        return status == noErr ? value : nil
    }

    private static func pid(_ object: AudioObjectID) -> pid_t? {
        var address = address(kAudioProcessPropertyPID)
        var value: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        let status = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, UnsafeMutableRawPointer(ptr))
        }
        return status == noErr ? value : nil
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, UnsafeMutableRawPointer(ptr))
        }
        guard status == noErr, let value else { return nil }
        // Core Audio returns CF properties retained (+1).
        let string = value.takeRetainedValue() as String
        return string.isEmpty ? nil : string
    }
}

/// Optional seam for the active tab URL of a browser holding the mic. The default provider
/// returns nil (generic browser rules apply); a real provider needs Automation or Accessibility
/// consent and is out of scope for this module.
public protocol BrowserURLProviding: Sendable {
    func activeURL(bundleID: String, pid: Int32) async -> URL?
}

public struct NoBrowserURLs: BrowserURLProviding {
    public init() {}
    public func activeURL(bundleID: String, pid: Int32) async -> URL? { nil }
}

/// Polls the microphone probe and drives `CallDetector`. Events are delivered through
/// `events()`; only app identities and provider names are ever logged.
public actor MicrophoneActivityMonitor {
    private let probe: any ActiveMicrophoneProbing
    private let browserURLs: any BrowserURLProviding
    private var detector: CallDetector
    private let epoch = ContinuousClock.now
    private var pollTask: Task<Void, Never>?
    private var observers: [UUID: AsyncStream<CallDetectorEvent>.Continuation] = [:]

    public init(probe: any ActiveMicrophoneProbing = ActiveMicrophoneProbe(), browserURLs: any BrowserURLProviding = NoBrowserURLs(), configuration: CallDetector.Configuration = CallDetector.Configuration()) {
        self.probe = probe
        self.browserURLs = browserURLs
        self.detector = CallDetector(configuration: configuration)
    }

    public var activeCalls: [CallDetection] { detector.activeCalls }

    public func events() -> AsyncStream<CallDetectorEvent> {
        let (stream, continuation) = AsyncStream<CallDetectorEvent>.makeStream(bufferingPolicy: .bufferingNewest(32))
        let id = UUID()
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            Task { await self.removeObserver(id) }
        }
        return stream
    }

    /// Starts polling at `interval` (default 1 s). Idempotent.
    public func start(interval: Duration = .seconds(1)) {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.poll()
                try? await Task.sleep(for: interval)
            }
        }
        LVLog.capture.info("call_monitor_started")
    }

    public func stop() {
        pollTask?.cancel()
        pollTask = nil
        detector.reset()
        LVLog.capture.info("call_monitor_stopped")
    }

    public func snooze(appID: String) {
        detector.snooze(appID: appID)
    }

    /// One probe + detector step at the monitor's monotonic time.
    @discardableResult
    public func poll() async -> [CallDetectorEvent] {
        await poll(at: (ContinuousClock.now - epoch) / .seconds(1))
    }

    /// One probe + detector step at an explicit monotonic time (seconds). Used by tests.
    @discardableResult
    public func poll(at time: Double) async -> [CallDetectorEvent] {
        let activity = probe.callActivity()
        var processes = activity?.inputs ?? []
        for index in processes.indices {
            guard let bundleID = processes[index].bundleID, case .browser = CallAppCatalog.match(bundleID: bundleID) else { continue }
            processes[index].browserURL = await browserURLs.activeURL(bundleID: bundleID, pid: processes[index].pid)
        }
        let events = detector.observe(processes, at: time, playback: activity?.playback ?? [],
                                      inputAvailable: activity != nil, sessionLocked: activity?.sessionLocked ?? false)
        for event in events {
            switch event {
            case .callDetected(let d):
                LVLog.capture.info("call_detected kind=\(d.kind.rawValue, privacy: .public) provider=\(d.provider?.rawValue ?? "none", privacy: .public)")
            case .callEnded(let d, _):
                LVLog.capture.info("call_ended provider=\(d.provider?.rawValue ?? "none", privacy: .public)")
            }
            for continuation in observers.values { continuation.yield(event) }
        }
        return events
    }

    private func removeObserver(_ id: UUID) {
        observers[id] = nil
    }
}

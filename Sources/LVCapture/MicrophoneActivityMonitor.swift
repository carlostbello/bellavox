import AppKit
import CoreAudio
import Darwin
import Foundation
import LVCore

/// Lists processes currently running microphone input.
public protocol ActiveMicrophoneProbing: Sendable {
    func activeInputProcesses() -> [MicrophoneProcess]
}

/// Core Audio process-object probe (macOS 14.2+ HAL API). Reads
/// `kAudioHardwarePropertyProcessObjectList`, then per process `kAudioProcessPropertyIsRunningInput`,
/// `kAudioProcessPropertyPID` and `kAudioProcessPropertyBundleID`. This is HAL metadata only: it
/// needs no microphone, screen recording or accessibility permission and reads no audio.
public struct ActiveMicrophoneProbe: ActiveMicrophoneProbing {
    public init() {}

    public func activeInputProcesses() -> [MicrophoneProcess] {
        Self.processObjects().compactMap { object in
            guard Self.uint32(object, kAudioProcessPropertyIsRunningInput) == 1 else { return nil }
            guard let pid = Self.pid(object), pid > 0, pid != getpid() else { return nil }
            let bundleID = Self.string(object, kAudioProcessPropertyBundleID)
                ?? Self.browserOwner(of: pid, applicationID: { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier },
                                     parentPID: Self.parentPID)
            return MicrophoneProcess(pid: pid, bundleID: bundleID)
        }
    }

    /// Some browser audio helpers appear in Core Audio without a bundle ID. Walk only a short
    /// process lineage, stop at the first identified application, and fail closed on missing data.
    /// This reads process metadata only; it doesn't inspect tabs or ask for Automation or AX.
    static func browserOwner(of pid: pid_t, applicationID: (pid_t) -> String?, parentPID: (pid_t) -> pid_t?) -> String? {
        var current = pid
        var visited: Set<pid_t> = []
        for _ in 0..<8 {
            guard current > 1, visited.insert(current).inserted else { return nil }
            if let bundleID = applicationID(current), !bundleID.isEmpty {
                guard case .browser(let id) = CallAppCatalog.match(bundleID: bundleID) else { return nil }
                return id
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

    static func processObjects() -> [AudioObjectID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: Int(size) / MemoryLayout<AudioObjectID>.size)
        let status = objects.withUnsafeMutableBytes { buffer in
            AudioObjectGetPropertyData(system, &address, 0, nil, &size, buffer.baseAddress!)
        }
        guard status == noErr else { return [] }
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
        var processes = probe.activeInputProcesses()
        for index in processes.indices {
            guard let bundleID = processes[index].bundleID, case .browser = CallAppCatalog.match(bundleID: bundleID) else { continue }
            processes[index].browserURL = await browserURLs.activeURL(bundleID: bundleID, pid: processes[index].pid)
        }
        let events = detector.observe(processes, at: time)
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

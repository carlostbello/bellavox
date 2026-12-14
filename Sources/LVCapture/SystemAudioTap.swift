import os
import AudioToolbox
import CoreAudio
import Foundation
import LVCore
import Synchronization

/// `kAudioObjectUnknown` as an `AudioObjectID`.
let unknownAudioObject = AudioObjectID(kAudioObjectUnknown)

/// Which system audio a meeting records.
public enum SystemAudioScope: Sendable, Equatable, Hashable, Codable {
    /// Every process's output except BellaVox itself, clocked by the default output device
    /// (the original behaviour and the default).
    case everything
    /// Only the given processes (e.g. one call app and its audio helpers). Each pid is translated
    /// to its Core Audio process object (`kAudioHardwarePropertyTranslatePIDToProcessObject`);
    /// pids without one (not running, or not yet producing audio) are skipped, and the tap fails
    /// if none resolve. Re-resolved on every tap refresh.
    case processes([pid_t])
    /// Only Core Audio process objects whose reported bundle identifier exactly matches.
    case application(bundleID: String)
    /// Everything (except BellaVox) destined for one output device, by device UID.
    case device(uid: String)

    /// Whether the tap must be rebuilt when the default output device changes.
    public var followsDefaultOutput: Bool {
        switch self {
        case .everything, .processes, .application: return true
        case .device: return false
        }
    }

    var isApplicationScoped: Bool {
        if case .application = self { return true }
        return false
    }
}

/// What to build for a `SystemAudioScope`, resolved against the current HAL state. Pure, so the
/// scope logic is unit-tested without Core Audio.
struct SystemTapPlan: Equatable {
    enum Kind: Equatable {
        /// Stereo global tap excluding these process objects.
        case globalExcluding([AudioObjectID])
        /// Stereo mixdown of exactly these process objects.
        case mixdown([AudioObjectID])
        /// Tap of one device's stream 0, excluding these process objects.
        case deviceExcluding([AudioObjectID], uid: String)
    }

    let kind: Kind
    /// UID of the aggregate's main (clock) sub-device; nil builds a tap-only aggregate.
    let clockDeviceUID: String?

    /// Status thrown when a `.processes` scope resolves no process object.
    static let noProcessStatus = Int32(bitPattern: UInt32(kAudioHardwareBadObjectError))
    /// Status thrown for an empty device UID.
    static let badDeviceStatus = Int32(bitPattern: UInt32(kAudioHardwareBadDeviceError))

    static func make(
        scope: SystemAudioScope,
        ownPID: pid_t = getpid(),
        ownProcess: AudioObjectID?,
        defaultOutputUID: String?,
        applicationProcesses: (String) -> [AudioObjectID] = { _ in [] },
        resolve: (pid_t) -> AudioObjectID?
    ) throws -> SystemTapPlan {
        let excluded = ownProcess.map { [$0] } ?? []
        switch scope {
        case .everything:
            return SystemTapPlan(kind: .globalExcluding(excluded), clockDeviceUID: defaultOutputUID)
        case .processes(let pids):
            var objects: [AudioObjectID] = []
            for pid in pids where pid > 0 && pid != ownPID {
                guard let object = resolve(pid), object != unknownAudioObject, !objects.contains(object) else { continue }
                objects.append(object)
            }
            guard !objects.isEmpty else { throw CaptureError.tapCreationFailed(status: noProcessStatus) }
            return SystemTapPlan(kind: .mixdown(objects), clockDeviceUID: defaultOutputUID)
        case .application(let bundleID):
            guard !bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CaptureError.tapCreationFailed(status: noProcessStatus)
            }
            let objects = Set(applicationProcesses(bundleID)).subtracting(excluded + [unknownAudioObject])
            guard !objects.isEmpty else { throw CaptureError.tapCreationFailed(status: noProcessStatus) }
            return SystemTapPlan(kind: .mixdown(objects.sorted()), clockDeviceUID: defaultOutputUID)
        case .device(let uid):
            guard !uid.isEmpty else { throw CaptureError.tapCreationFailed(status: badDeviceStatus) }
            return SystemTapPlan(kind: .deviceExcluding(excluded, uid: uid), clockDeviceUID: uid)
        }
    }

    func makeDescription() -> CATapDescription {
        let description: CATapDescription
        switch kind {
        case .globalExcluding(let excluded):
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
            description.isExclusive = true // the process list is an exclusion list
        case .mixdown(let included):
            description = CATapDescription(stereoMixdownOfProcesses: included)
            description.isExclusive = false // the process list is an inclusion list
        case .deviceExcluding(let excluded, let uid):
            description = CATapDescription(excludingProcesses: excluded, deviceUID: uid, stream: 0)
            description.isExclusive = true
        }
        return description
    }
}

/// Detects sustained digital silence on a source and says when to refresh its tap. A process tap
/// can keep running yet deliver only zeros (route changes, a call app restarting its audio
/// process, a `.processes` scope whose process object appeared later); rebuilding it in place
/// recovers. Backs off exponentially while the silence persists, so a meeting where nothing is
/// playing does not churn HAL devices. Pure value type; confine to one queue.
public struct DigitalSilenceMonitor: Sendable, Equatable {
    public struct Policy: Sendable, Equatable, Codable {
        public var enabled: Bool
        /// Silence that triggers the first refresh.
        public var silenceSeconds: Double
        /// Upper bound for the doubling interval between refreshes during one silence.
        public var maxIntervalSeconds: Double
        /// Peak at or below this counts as digital silence (≈ -100 dBFS).
        public var floor: Float

        public init(enabled: Bool = true, silenceSeconds: Double = 8, maxIntervalSeconds: Double = 120, floor: Float = 1e-5) {
            self.enabled = enabled
            self.silenceSeconds = max(0.1, silenceSeconds)
            self.maxIntervalSeconds = max(self.silenceSeconds, maxIntervalSeconds)
            self.floor = max(0, floor)
        }

        public static let disabled = Policy(enabled: false)
    }

    public let policy: Policy
    /// Continuous digital silence observed since the last signal or refresh.
    public private(set) var silentSeconds: Double = 0
    /// Silence needed before the next refresh.
    public private(set) var currentInterval: Double
    public private(set) var refreshCount = 0

    public init(policy: Policy = Policy()) {
        self.policy = policy
        self.currentInterval = policy.silenceSeconds
    }

    /// Feeds one canonical chunk. Returns true when the tap should be refreshed now.
    public mutating func observe(_ samples: [Float], sampleRate: Double = CanonicalAudio.sampleRate) -> Bool {
        guard policy.enabled, !samples.isEmpty, sampleRate > 0 else { return false }
        var peak: Float = 0
        for sample in samples {
            let magnitude = abs(sample)
            if magnitude.isFinite { peak = max(peak, magnitude) }
        }
        if peak > policy.floor {
            silentSeconds = 0
            currentInterval = policy.silenceSeconds
            return false
        }
        silentSeconds += Double(samples.count) / sampleRate
        // Tolerance: summing per-chunk durations accumulates rounding error.
        guard silentSeconds + 1e-6 >= currentInterval else { return false }
        silentSeconds = 0
        currentInterval = min(currentInterval * 2, policy.maxIntervalSeconds)
        refreshCount += 1
        return true
    }

    public mutating func reset() {
        silentSeconds = 0
        currentInterval = policy.silenceSeconds
    }
}

/// System audio via a Core Audio process tap (macOS 14.2+): a private, unmuted, stereo tap
/// scoped by `SystemAudioScope` (default: global, excluding this process), wrapped in a private
/// aggregate device whose IOProc block copies into a `StampedSampleRing`.
///
/// Teardown (IOProc, aggregate device, tap, sample-rate listeners) happens in `stop()` and again
/// in `deinit`, so a private HAL device or listener is never orphaned. Owned by one actor; not
/// thread-safe.
///
/// Sample-rate changes: once running, the tap listens for `kAudioDevicePropertyNominalSampleRate`
/// on its clock device (the tapped output device) and on its aggregate. A Bluetooth headset that
/// drops from A2DP (44.1/48 kHz) to HFP (16/24 kHz) when a call opens its mic changes the rate of
/// the *same* device, which the default-output listener never sees; the IOProc would keep
/// stamping blocks with the stale rate and skew every timestamp. `onSampleRateChange` fires (on
/// `listenerQueue`, with this tap's `id`) when a rate differs from the one captured at start, so
/// the owner can rebuild the tap.
///
/// COMPILER/RUNTIME CONFIRMATION NEEDED (no build was run):
/// - `CATapDescription(stereoGlobalTapButExcludeProcesses:)` is assumed to take `[AudioObjectID]`
///   in Swift (as the public AudioCap sample uses for `stereoMixdownOfProcesses:`).
/// - The IOProc buffer list is assumed to be in `kAudioTapPropertyFormat` (Float32); both
///   interleaved and one-buffer-per-channel layouts are handled.
/// - When System Audio Recording is denied, the HAL may deliver silence rather than an error;
///   there is no public preflight API, and private TCC SPI is deliberately not used.
final class SystemAudioTap {
    private var tapID = unknownAudioObject
    private var aggregateID = unknownAudioObject
    private var procID: AudioDeviceIOProcID?
    private var running = false
    private var rateListeners: [SampleRateListenerToken] = []
    let scope: SystemAudioScope
    /// Identity passed to `onSampleRateChange`, so a late callback from a replaced tap is ignored.
    let id = UUID()
    private let listenerQueue: DispatchQueue
    private let onSampleRateChange: (@Sendable (UUID) -> Void)?

    static let defaultListenerQueue = DispatchQueue(label: "app.localvoice.capture.tap-listeners")

    init(scope: SystemAudioScope = .everything, listenerQueue: DispatchQueue = SystemAudioTap.defaultListenerQueue, onSampleRateChange: (@Sendable (UUID) -> Void)? = nil) {
        self.scope = scope
        self.listenerQueue = listenerQueue
        self.onSampleRateChange = onSampleRateChange
    }

    deinit {
        teardown()
    }

    /// Creates the tap, aggregate device and IOProc, starts IO, and returns the ring.
    /// Throws `CaptureError.tapCreationFailed(status:)` (or `.converterFailed` for an
    /// unsupported tap format). Partial setup is torn down before throwing.
    func start() throws -> StampedSampleRing {
        teardown()
        do {
            return try setUp()
        } catch {
            teardown()
            throw error
        }
    }

    func stop() {
        teardown()
    }

    /// Installs a HAL listener for default-output-device changes; the handler runs on the token's
    /// queue. Remove it with `removeDefaultOutputListener`.
    static func addDefaultOutputListener(queue: DispatchQueue, handler: @escaping @Sendable (UUID) -> Void) -> DefaultOutputListenerToken? {
        let token = DefaultOutputListenerToken(queue: queue, handler: handler)
        var address = globalAddress(kAudioHardwarePropertyDefaultOutputDevice)
        let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, token.block)
        return status == noErr ? token : nil
    }

    static func removeDefaultOutputListener(_ token: DefaultOutputListenerToken) {
        var address = globalAddress(kAudioHardwarePropertyDefaultOutputDevice)
        let status = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, token.queue, token.block)
        if status != noErr {
            // Surfaces a block-identity mismatch (leaked listener) during runner verification.
            LVLog.capture.error("default output listener removal failed status=\(status, privacy: .public)")
        }
    }

    static func addSampleRateListener(_ token: SampleRateListenerToken) -> Bool {
        var address = globalAddress(kAudioDevicePropertyNominalSampleRate)
        return AudioObjectAddPropertyListenerBlock(token.device, &address, token.queue, token.block) == noErr
    }

    static func removeSampleRateListener(_ token: SampleRateListenerToken) {
        token.invalidate()
        var address = globalAddress(kAudioDevicePropertyNominalSampleRate)
        let status = AudioObjectRemovePropertyListenerBlock(token.device, &address, token.queue, token.block)
        // The aggregate may already be destroyed (its listeners go with it); anything else leaks.
        if status != noErr, status != kAudioHardwareBadObjectError {
            LVLog.capture.error("sample-rate listener removal failed status=\(status, privacy: .public)")
        }
    }

    private func setUp() throws -> StampedSampleRing {
        let plan = try SystemTapPlan.make(
            scope: scope,
            ownProcess: Self.ownProcessObject(),
            defaultOutputUID: Self.defaultOutputDeviceUID(),
            applicationProcesses: Self.processObjects(forBundleID:),
            resolve: Self.processObject(for:)
        )
        let description = plan.makeDescription()
        description.uuid = UUID()
        description.name = "BellaVox System Audio"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var newTap = unknownAudioObject
        var status = AudioHardwareCreateProcessTap(description, &newTap)
        guard status == noErr, newTap != unknownAudioObject else {
            throw CaptureError.tapCreationFailed(status: status)
        }
        tapID = newTap

        let format = try Self.tapFormat(newTap)
        let isFloat = (format.mFormatFlags & AudioFormatFlags(kAudioFormatFlagIsFloat)) != 0
        guard format.mFormatID == AudioFormatID(kAudioFormatLinearPCM), isFloat, format.mBitsPerChannel == 32,
              StampedSampleRing.supports(rate: format.mSampleRate, channels: Int(format.mChannelsPerFrame))
        else { throw CaptureError.converterFailed }

        var aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "BellaVox Tap",
            kAudioAggregateDeviceUIDKey: "app.localvoice.tap." + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                ] as [String: Any],
            ],
        ]
        // Clock the aggregate from the default (main) output device, as Apple's tap sample does
        // (or from the tapped device for a `.device` scope). If that device also has inputs
        // (USB/Bluetooth headsets, displays, docks) its input streams come first in the IOProc
        // buffer list; the IO block selects only the tap's trailing buffers, so a headset mic can
        // never leak into the system track.
        if let outputUID = plan.clockDeviceUID {
            aggregate[kAudioAggregateDeviceMainSubDeviceKey] = outputUID
            aggregate[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: outputUID] as [String: Any]]
        }
        var newAggregate = unknownAudioObject
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &newAggregate)
        guard status == noErr, newAggregate != unknownAudioObject else {
            throw CaptureError.tapCreationFailed(status: status)
        }
        aggregateID = newAggregate

        // With drift compensation the tap is delivered at the aggregate's nominal rate, which can
        // differ from the tap format (e.g. a 96 kHz DAC or 16 kHz Bluetooth HFP). Stamp blocks with
        // the rate the IOProc actually runs at. Confirm on the runner across output rates.
        let ioRate = Self.nominalSampleRate(newAggregate) ?? format.mSampleRate
        guard StampedSampleRing.supports(rate: ioRate, channels: Int(format.mChannelsPerFrame)) else {
            throw CaptureError.converterFailed
        }
        let ring = StampedSampleRing.sized(sampleRate: ioRate, channels: Int(format.mChannelsPerFrame), seconds: 4)
        let tapNonInterleaved = (format.mFormatFlags & AudioFormatFlags(kAudioFormatFlagIsNonInterleaved)) != 0
        let block = SystemTapIOBlockFactory.makeIOBlock(
            ring: ring,
            sampleRate: ioRate,
            tapChannels: Int(format.mChannelsPerFrame),
            tapNonInterleaved: tapNonInterleaved
        )
        var newProc: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&newProc, newAggregate, nil, block)
        guard status == noErr, let newProc else {
            throw CaptureError.tapCreationFailed(status: status)
        }
        procID = newProc

        status = AudioDeviceStart(newAggregate, newProc)
        guard status == noErr else { throw CaptureError.tapCreationFailed(status: status) }
        running = true
        installRateListeners(aggregate: newAggregate, aggregateRate: ioRate, clockDeviceUID: plan.clockDeviceUID)
        LVLog.capture.info("system audio tap started rate=\(ioRate, privacy: .public) channels=\(format.mChannelsPerFrame, privacy: .public) scope=\(Self.scopeKind(self.scope), privacy: .public)")
        return ring
    }

    private static func processObjects(forBundleID bundleID: String) -> [AudioObjectID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = globalAddress(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioObjectID>.stride)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
              size > 0, size.isMultiple(of: stride) else { return [] }
        var objects = [AudioObjectID](repeating: unknownAudioObject, count: Int(size / stride))
        let status = objects.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(system, &address, 0, nil, &size, $0.baseAddress!)
        }
        guard status == noErr, size.isMultiple(of: stride), Int(size / stride) <= objects.count else { return [] }
        return objects.prefix(Int(size / stride)).filter { object in
            var address = globalAddress(kAudioProcessPropertyBundleID)
            var id: Unmanaged<CFString>?
            var size = UInt32(MemoryLayout.size(ofValue: id))
            guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &id) == noErr,
                  let id else { return false }
            return id.takeRetainedValue() as String == bundleID
        }
    }

    /// Listens for nominal-rate changes on the clock device and the aggregate. Best effort: a
    /// listener that cannot be installed is logged and the tap still runs.
    private func installRateListeners(aggregate: AudioObjectID, aggregateRate: Double, clockDeviceUID: String?) {
        guard let onSampleRateChange else { return }
        let tapID = id
        var targets: [(AudioObjectID, Double)] = [(aggregate, aggregateRate)]
        if let uid = clockDeviceUID, let device = Self.deviceID(forUID: uid), let rate = Self.nominalSampleRate(device) {
            targets.append((device, rate))
        }
        for (device, rate) in targets {
            let token = SampleRateListenerToken(device: device, initialRate: rate, queue: listenerQueue) {
                onSampleRateChange(tapID)
            }
            if Self.addSampleRateListener(token) {
                rateListeners.append(token)
            } else {
                LVLog.capture.error("system audio sample-rate listener could not be installed")
            }
        }
    }

    private func removeRateListeners() {
        for token in rateListeners { Self.removeSampleRateListener(token) }
        rateListeners.removeAll()
    }

    private func teardown() {
        // Listeners first: a rate change caused by our own teardown must not trigger a restart.
        removeRateListeners()
        if let procID, aggregateID != unknownAudioObject {
            if running { _ = AudioDeviceStop(aggregateID, procID) }
            _ = AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        running = false
        if aggregateID != unknownAudioObject {
            _ = AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = unknownAudioObject
        }
        if tapID != unknownAudioObject {
            _ = AudioHardwareDestroyProcessTap(tapID)
            tapID = unknownAudioObject
        }
    }

    // MARK: Property helpers

    private static func globalAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    /// Content-free scope label for logs (never pids or device names).
    static func scopeKind(_ scope: SystemAudioScope) -> String {
        switch scope {
        case .everything: return "everything"
        case .processes(let pids): return "processes(\(pids.count))"
        case .application: return "application"
        case .device: return "device"
        }
    }

    /// This process's Core Audio process object, if it has one (it may not until it plays audio).
    static func ownProcessObject() -> AudioObjectID? {
        processObject(for: getpid())
    }

    /// The Core Audio process object for `pid`, if that process has one.
    static func processObject(for pid: pid_t) -> AudioObjectID? {
        var address = globalAddress(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = pid
        var object = unknownAudioObject
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &pid) { pidPtr in
            withUnsafeMutablePointer(to: &object) { objPtr in
                AudioObjectGetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject), &address,
                    UInt32(MemoryLayout<pid_t>.size), UnsafeRawPointer(pidPtr),
                    &size, UnsafeMutableRawPointer(objPtr)
                )
            }
        }
        guard status == noErr, object != unknownAudioObject else { return nil }
        return object
    }

    static func nominalSampleRate(_ device: AudioObjectID) -> Double? {
        var address = globalAddress(kAudioDevicePropertyNominalSampleRate)
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = withUnsafeMutablePointer(to: &rate) { ptr in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, UnsafeMutableRawPointer(ptr))
        }
        guard status == noErr, rate.isFinite, rate > 0 else { return nil }
        return rate
    }

    /// The device object for a device UID, if one is present.
    static func deviceID(forUID uid: String) -> AudioObjectID? {
        var address = globalAddress(kAudioHardwarePropertyTranslateUIDToDevice)
        var cfUID: CFString = uid as CFString
        var device = unknownAudioObject
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { uidPtr in
            withUnsafeMutablePointer(to: &device) { devPtr in
                AudioObjectGetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject), &address,
                    UInt32(MemoryLayout<CFString>.size), UnsafeRawPointer(uidPtr),
                    &size, UnsafeMutableRawPointer(devPtr)
                )
            }
        }
        guard status == noErr, device != unknownAudioObject else { return nil }
        return device
    }

    static func tapFormat(_ tap: AudioObjectID) throws -> AudioStreamBasicDescription {
        var address = globalAddress(kAudioTapPropertyFormat)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = withUnsafeMutablePointer(to: &format) { ptr in
            AudioObjectGetPropertyData(tap, &address, 0, nil, &size, UnsafeMutableRawPointer(ptr))
        }
        guard status == noErr else { throw CaptureError.tapCreationFailed(status: status) }
        return format
    }

    static func defaultOutputDeviceUID() -> String? {
        // The main output device, not `DefaultSystemOutputDevice` (alerts / sound effects).
        var address = globalAddress(kAudioHardwarePropertyDefaultOutputDevice)
        var device = unknownAudioObject
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var status = withUnsafeMutablePointer(to: &device) { ptr in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, UnsafeMutableRawPointer(ptr))
        }
        guard status == noErr, device != unknownAudioObject else { return nil }

        address = globalAddress(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        status = withUnsafeMutablePointer(to: &uid) { ptr in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, UnsafeMutableRawPointer(ptr))
        }
        guard status == noErr, let uid else { return nil }
        // Core Audio returns CF properties retained (+1).
        return uid.takeRetainedValue() as String
    }
}

/// Holds ONE Objective-C block object for a HAL property listener. Core Audio removes block
/// listeners by block identity, so the very same `@convention(block)` value must be passed to
/// add and remove; re-bridging a Swift closure at each call would never match (Neon re-review #1).
final class DefaultOutputListenerToken: @unchecked Sendable {
    let id = UUID()
    let queue: DispatchQueue
    let block: @convention(block) (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void

    init(queue: DispatchQueue, handler: @escaping @Sendable (UUID) -> Void) {
        self.queue = queue
        self.block = { [id] _, _ in handler(id) }
    }
}

/// One nominal-sample-rate listener on one device. Like `DefaultOutputListenerToken`, it holds
/// the single block object used for both add and remove. The block re-reads the rate and fires
/// only on a real change from `initialRate` (HAL also notifies on no-op writes), at most once per
/// token: the owner rebuilds the tap, which installs fresh tokens at the new rate.
final class SampleRateListenerToken: @unchecked Sendable {
    let device: AudioObjectID
    let initialRate: Double
    let queue: DispatchQueue
    let block: @convention(block) (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void
    private let state: SampleRateChangeLatch

    init(device: AudioObjectID, initialRate: Double, queue: DispatchQueue, handler: @escaping @Sendable () -> Void) {
        self.device = device
        self.initialRate = initialRate
        self.queue = queue
        let latch = SampleRateChangeLatch(initialRate: initialRate)
        self.state = latch
        self.block = { _, _ in
            if latch.observe(SystemAudioTap.nominalSampleRate(device)) { handler() }
        }
    }

    /// Stops any further firing (an already-queued notification becomes a no-op).
    func invalidate() { state.invalidate() }
}

/// Decides whether a nominal-rate notification is a real change worth a tap rebuild. Fires at
/// most once, never after `invalidate()`. Thread-safe; pure apart from its latch, so unit-tested.
final class SampleRateChangeLatch: Sendable {
    /// Rates closer than this are the same rate (HAL reports exact values; this absorbs float noise).
    static let tolerance = 0.5
    let initialRate: Double
    private let fired = Mutex<Bool>(false)

    init(initialRate: Double) { self.initialRate = initialRate }

    static func isChange(from initial: Double, to current: Double?) -> Bool {
        guard let current, current.isFinite, current > 0 else { return false }
        return abs(current - initial) > tolerance
    }

    /// True exactly once: the first time `current` differs from the initial rate.
    func observe(_ current: Double?) -> Bool {
        guard Self.isChange(from: initialRate, to: current) else { return false }
        return fired.withLock { done in
            if done { return false }
            done = true
            return true
        }
    }

    func invalidate() { fired.withLock { $0 = true } }
}

/// Builds the IOProc block in a nonisolated context (see `MicrophoneTapFactory`).
enum SystemTapIOBlockFactory {
    /// Real-time HAL thread: copy into the preallocated ring, stamp host time, nothing else.
    /// Which buffers of the aggregate's input list belong to the tap. Sub-device inputs (if the
    /// output device is duplex) come first; the tap's stream is last. Returns nil when the list
    /// cannot contain the tap layout. Pure, so it is unit-tested with synthetic channel counts.
    static func tapBufferRange(bufferChannelCounts: [Int], tapChannels: Int, tapNonInterleaved: Bool) -> Range<Int>? {
        guard tapChannels > 0 else { return nil }
        let needed = tapNonInterleaved ? tapChannels : 1
        guard bufferChannelCounts.count >= needed else { return nil }
        let range = (bufferChannelCounts.count - needed)..<bufferChannelCounts.count
        for index in range {
            let expected = tapNonInterleaved ? 1 : tapChannels
            guard bufferChannelCounts[index] == expected else { return nil }
        }
        return range
    }

    static func makeIOBlock(ring: StampedSampleRing, sampleRate: Double, tapChannels: Int, tapNonInterleaved: Bool) -> AudioDeviceIOBlock {
        return { _, inputData, inputTime, _, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
            let bufferCount = buffers.count
            // Select the tap's trailing buffer(s) without allocating (real-time thread).
            let needed = tapNonInterleaved ? tapChannels : 1
            guard StampedSampleRing.supports(rate: sampleRate, channels: tapChannels), bufferCount >= needed else { return }
            let firstIndex = bufferCount - needed
            let first = buffers[firstIndex]
            let firstChannels = Int(first.mNumberChannels)
            guard firstChannels == (tapNonInterleaved ? 1 : tapChannels), let firstData = first.mData else { return }
            let stride = MemoryLayout<Float>.size * firstChannels
            guard Int(first.mDataByteSize).isMultiple(of: stride),
                  Int(bitPattern: firstData).isMultiple(of: MemoryLayout<Float>.alignment) else { return }
            let frames = Int(first.mDataByteSize) / stride
            guard frames > 0 else { return }

            let interleaved = !tapNonInterleaved && tapChannels > 1
            let channels = tapChannels
            let total = frames * channels
            guard ring.canAccept(sampleCount: total) else {
                ring.dropBlock(sampleCount: total)
                return
            }
            if interleaved {
                ring.samples.stage(firstData.assumingMemoryBound(to: Float.self), count: total, offset: 0)
            } else {
                for c in 0..<channels {
                    let b = buffers[firstIndex + c]
                    guard let p = b.mData, b.mNumberChannels == 1,
                          Int(bitPattern: p).isMultiple(of: MemoryLayout<Float>.alignment),
                          b.mDataByteSize == first.mDataByteSize
                    else { return } // nothing published; staged bytes are simply overwritten later
                    ring.samples.stage(p.assumingMemoryBound(to: Float.self), count: frames, offset: c * frames)
                }
            }
            let time = inputTime.pointee
            let ticks = time.mFlags.contains(.hostTimeValid) ? time.mHostTime : 0
            ring.commit(sampleCount: total, stamp: BlockStamp(
                hostTicks: ticks,
                sampleRate: sampleRate,
                frameCount: UInt32(truncatingIfNeeded: frames),
                channelCount: UInt16(truncatingIfNeeded: channels),
                flags: interleaved ? BlockStamp.interleavedFlag : 0
            ))
        }
    }
}

import CoreAudio
import Foundation
import IOKit
import LVCore

enum AudioObjectList {
    static func read(selector: AudioObjectPropertySelector) -> [AudioObjectID]? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = MicrophoneDevices.property(selector)
        for _ in 0..<3 {
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
            let result = read(byteCount: size) { capacity, destination in
                AudioObjectGetPropertyData(system, &address, 0, nil, &capacity, destination)
            }
            if let result { return result }
        }
        return nil
    }

    static func read(byteCount: UInt32, fill: (inout UInt32, UnsafeMutableRawPointer) -> OSStatus) -> [AudioObjectID]? {
        let stride = UInt32(MemoryLayout<AudioObjectID>.stride)
        guard byteCount.isMultiple(of: stride), byteCount <= 1_048_576 else { return nil }
        guard byteCount > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(byteCount / stride))
        var written = byteCount
        let status = ids.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return kAudioHardwareUnspecifiedError }
            return fill(&written, base)
        }
        guard status == noErr, written <= byteCount, written.isMultiple(of: stride) else { return nil }
        return Array(ids.prefix(Int(written / stride)))
    }
}

public struct MicrophoneDevice: Identifiable, Equatable, Sendable {
    public enum Transport: Sendable {
        case builtIn, bluetooth, virtual, continuity, other
    }

    public let id: String
    public let name: String
    public let transport: Transport
    let audioID: AudioDeviceID
}

public struct MicrophoneSelection: Equatable, Sendable {
    public let uid: String?
    public let avoidBluetooth: Bool

    public init(uid: String? = nil, avoidBluetooth: Bool = true) {
        self.uid = uid
        self.avoidBluetooth = avoidBluetooth
    }

    public init(_ settings: AppSettings) {
        self.init(uid: settings.microphoneUID, avoidBluetooth: settings.avoidBluetoothMicrophone)
    }
}

public struct MicrophoneDevices: Equatable, Sendable {
    public let inputs: [MicrophoneDevice]
    public let defaultUID: String?
    public let lidClosed: Bool
    var serviceRestarted = false

    func canReuse(_ device: MicrophoneDevice, selection: MicrophoneSelection) -> Bool {
        !serviceRestarted && device == resolve(selection).input
    }

    public struct Route: Equatable, Sendable {
        public let input: MicrophoneDevice?
        public let missingSelection: Bool
        public let lidDisabled: MicrophoneDevice?
        public let bypassedBluetooth: MicrophoneDevice?
    }

    public func isOffWithLidClosed(_ device: MicrophoneDevice) -> Bool {
        lidClosed && device.transport == .builtIn
    }

    public func resolve(_ selection: MicrophoneSelection) -> Route {
        let selected = inputs.first { $0.id == selection.uid }
        if let selected, !isOffWithLidClosed(selected) {
            return Route(input: selected, missingSelection: false, lidDisabled: nil, bypassedBluetooth: nil)
        }
        let preferred = inputs.first { $0.id == defaultUID }
        let usableDefault = preferred.flatMap { isOffWithLidClosed($0) ? nil : $0 }
        let avoided = selection.avoidBluetooth && usableDefault?.transport == .bluetooth
        let standIns = inputs.filter {
            !isOffWithLidClosed($0) && $0.transport != .virtual && $0.transport != .continuity
        }
        let standby = standIns.first { $0.transport == .builtIn }
            ?? standIns.first { !selection.avoidBluetooth || $0.transport != .bluetooth }
        let input = (!avoided ? usableDefault : nil) ?? standby ?? usableDefault ?? standIns.first
        return Route(input: input, missingSelection: selection.uid != nil && selected == nil,
                     lidDisabled: selected ?? (preferred != usableDefault ? preferred : nil),
                     bypassedBluetooth: avoided && input != preferred ? preferred : nil)
    }

    public var menuInputs: [MicrophoneDevice] {
        inputs.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    #if DEBUG
    public static let bluetoothFixture = MicrophoneDevices(
        inputs: [
            MicrophoneDevice(id: "uiqa-headset", name: "AirPods Pro", transport: .bluetooth, audioID: 0),
            MicrophoneDevice(id: "uiqa-built-in", name: "MacBook Pro Microphone", transport: .builtIn, audioID: 0),
        ],
        defaultUID: "uiqa-headset",
        lidClosed: false
    )
    #endif

    private static let system = AudioObjectID(kAudioObjectSystemObject)

    public static func current() -> MicrophoneDevices {
        let inputs = AudioObjectList.read(selector: kAudioHardwarePropertyDevices)?.compactMap(input) ?? []
        let defaultID = number(system, kAudioHardwarePropertyDefaultInputDevice)
        return MicrophoneDevices(inputs: inputs, defaultUID: inputs.first { $0.audioID == defaultID }?.id,
                                 lidClosed: clamshellClosed())
    }

    private static func input(_ device: AudioDeviceID) -> MicrophoneDevice? {
        var streams = property(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &size) == noErr, size > 0,
              let alive = number(device, kAudioDevicePropertyDeviceIsAlive), alive != 0,
              let uid = string(device, kAudioDevicePropertyDeviceUID),
              let name = string(device, kAudioObjectPropertyName) else { return nil }
        let transport: MicrophoneDevice.Transport
        switch number(device, kAudioDevicePropertyTransportType) {
        case kAudioDeviceTransportTypeBuiltIn:
            let source = number(device, kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeInput)
            transport = uid.contains("HeadphoneInput") || source == 0x656d6963 || source == 0x6c696e65
                ? .other : .builtIn
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            transport = .bluetooth
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate:
            transport = .virtual
        case 0x63637764, 0x6363776c: // 'ccwd', 'ccwl': wired/wireless Continuity Capture
            transport = .continuity
        default:
            transport = .other
        }
        return MicrophoneDevice(id: uid, name: name, transport: transport, audioID: device)
    }

    private static func clamshellClosed() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool ?? false
    }

    fileprivate static func property(_ selector: AudioObjectPropertySelector,
                                     scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func number(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector,
                               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var address = property(selector, scope: scope)
        var result: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: result))
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &result) == noErr else { return nil }
        return result
    }

    private static func string(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = property(selector)
        var result: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: result))
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &result) == noErr else { return nil }
        return result?.takeRetainedValue() as String?
    }
}

/// Owns the Core Audio system listener registrations for as long as the app needs route updates.
public final class MicrophoneDeviceObserver {
    private final class LidCallback: Sendable {
        let run: @Sendable (MicrophoneDevices) -> Void
        init(_ run: @escaping @Sendable (MicrophoneDevices) -> Void) { self.run = run }
    }

    private let queue = DispatchQueue(label: "app.localvoice.capture.devices")
    private let block: AudioObjectPropertyListenerBlock
    private var selectors: [AudioObjectPropertySelector] = []
    private let lidCallback: LidCallback
    private var lidPort: IONotificationPortRef?
    private var lidNotification: io_object_t = 0

    public init(changed: @escaping @Sendable (MicrophoneDevices) -> Void) {
        lidCallback = LidCallback(changed)
        let changes = RouteChangeGate()
        block = { [queue] count, addresses in
            let properties = UnsafeBufferPointer(start: addresses, count: Int(count))
            if properties.contains(where: { $0.mSelector == kAudioHardwarePropertyServiceRestarted }) {
                var snapshot = MicrophoneDevices.current()
                snapshot.serviceRestarted = true
                changed(snapshot)
            } else {
                changes.request(on: queue) { changed(.current()) }
            }
        }
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyServiceRestarted] {
            var address = MicrophoneDevices.property(selector)
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block) == noErr {
                selectors.append(selector)
            }
        }
        watchLid()
    }

    private func watchLid() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        let status = IOServiceAddInterestNotification(
            port, service, kIOGeneralInterest, { refcon, _, message, _ in
                // kIOPMMessageClamshellStateChange is a function-style macro in the SDK.
                guard message == 0xE003_4100, let refcon else { return }
                Unmanaged<LidCallback>.fromOpaque(refcon).takeUnretainedValue().run(.current())
            }, Unmanaged.passUnretained(lidCallback).toOpaque(), &lidNotification
        )
        guard status == KERN_SUCCESS else {
            IONotificationPortDestroy(port)
            return
        }
        lidPort = port
        IONotificationPortSetDispatchQueue(port, queue)
    }

    deinit {
        if let lidPort {
            IONotificationPortSetDispatchQueue(lidPort, nil)
            IOObjectRelease(lidNotification)
            IONotificationPortDestroy(lidPort)
            // Keep the callback context alive until an in-flight callback leaves the queue.
            queue.async { [lidCallback] in withExtendedLifetime(lidCallback) {} }
        }
        for selector in selectors {
            var address = MicrophoneDevices.property(selector)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
        }
    }
}

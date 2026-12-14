import AVFAudio
import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import LVCore
import Synchronization

final class RouteChangeGate: Sendable {
    private let pending = Mutex(false)

    func request(on queue: DispatchQueue = .global(), _ handler: @escaping @Sendable () -> Void) {
        guard pending.withLock({ scheduled in
            guard !scheduled else { return false }
            scheduled = true
            return true
        }) else { return }
        queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            guard let self else { return }
            pending.withLock { $0 = false }
            handler()
        }
    }
}

/// Owns one `AVAudioEngine` whose input-node tap copies device-format blocks into a
/// `StampedSampleRing`. Not thread-safe: owned by one actor.
final class MicrophoneEngineHost {
    private let engine = AVAudioEngine()
    private var observer: (any NSObjectProtocol)?
    private var changes = RouteChangeGate()
    let id = UUID()
    private var tap = MicrophoneTapLifecycle()
    private(set) var device: MicrophoneDevice?

    deinit {
        stop()
    }

    private func boundDevice(_ audioUnit: AudioUnit) -> AudioDeviceID? {
        var currentID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: currentID))
        let currentStatus = AudioUnitGetProperty(
            audioUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &currentID, &size
        )
        guard currentStatus == noErr, size == MemoryLayout<AudioDeviceID>.size,
              currentID != kAudioObjectUnknown else { return nil }
        return currentID
    }

    private func withUnit<Value>(_ body: (AudioUnit) throws -> Value) throws -> Value {
        let input = engine.inputNode
        #if compiler(>=6.4) && canImport(AVFAudio, _version: 794)
        if #available(macOS 27, *) {
            return try input.withAudioUnit { unit in
                guard let unit else { throw CaptureError.noInputDevice }
                return try body(unit)
            }
        }
        #endif
        guard let unit = input.audioUnit else { throw CaptureError.noInputDevice }
        return try body(unit)
    }

    private func verifyBinding() throws {
        guard let device, try withUnit(boundDevice) == device.audioID else { throw CaptureError.noInputDevice }
    }

    func start(device: MicrophoneDevice?, ringSeconds: Double = 4) throws -> StampedSampleRing {
        guard self.device == nil else { throw CaptureError.engineStartFailed(status: -1) }
        guard let device else { throw CaptureError.noInputDevice }
        try withUnit { audioUnit in
            guard boundDevice(audioUnit) != device.audioID else { return }
            var audioID = device.audioID
            let status = AudioUnitSetProperty(
                audioUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                &audioID, UInt32(MemoryLayout.size(ofValue: audioID))
            )
            guard status == noErr else { throw CaptureError.engineStartFailed(status: status) }
            guard boundDevice(audioUnit) == device.audioID else { throw CaptureError.noInputDevice }
        }
        self.device = device
        return try activate(ringSeconds: ringSeconds)
    }

    func restartInPlace(ringSeconds: Double = 4) throws -> StampedSampleRing? {
        let input = engine.inputNode
        guard tap.installed else { throw CaptureError.noInputDevice }
        try verifyBinding()
        if tap.canResume(hardware: input.inputFormat(forBus: 0), output: input.outputFormat(forBus: 0)) {
            if !engine.isRunning { try engine.start() }
            try verifyBinding()
            return nil
        }
        #if compiler(>=6.4) && canImport(AVFAudio, _version: 794)
        if #available(macOS 27, *) {
            tap.detach { input.removeTap(onBus: 0) }
            return try activate(ringSeconds: ringSeconds)
        }
        #endif
        throw CaptureError.engineStartFailed(status: -1)
    }

    private func activate(ringSeconds: Double) throws -> StampedSampleRing {
        let engine = self.engine
        let input = engine.inputNode
        let hardware = input.inputFormat(forBus: 0)
        let output = input.outputFormat(forBus: 0)
        return try tap.activate(
            hardware: hardware, output: output, seconds: ringSeconds,
            install: { ring in
                try self.verifyBinding()
                guard hardware == input.inputFormat(forBus: 0), output == input.outputFormat(forBus: 0) else {
                    throw CaptureError.noInputDevice
                }
                try MicrophoneTapFactory.install(on: input, ring: ring)
            },
            start: {
                if !engine.isRunning {
                    engine.prepare()
                    try engine.start()
                }
                try self.verifyBinding()
            },
            remove: { input.removeTap(onBus: 0) }, stop: { engine.stop() }
        )
    }

    var ready: Bool {
        guard engine.isRunning, (try? verifyBinding()) != nil else { return false }
        let input = engine.inputNode
        return tap.canResume(hardware: input.inputFormat(forBus: 0), output: input.outputFormat(forBus: 0))
    }

    func observeChanges(_ handler: @escaping @Sendable (UUID) -> Void) {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        let notify: @Sendable () -> Void = { [changes, id] in changes.request { handler(id) } }
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in notify() }
        if !ready { notify() }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        changes = RouteChangeGate()
        guard tap.installed else { return }
        let engine = self.engine
        tap.detach { engine.inputNode.removeTap(onBus: 0) }
        engine.stop()
    }

    static var microphoneAuthorized: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }

    /// Microphone authorization; prompts once when undetermined.
    static func ensureMicrophonePermission() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if !granted { throw CaptureError.microphonePermissionDenied }
        default:
            throw CaptureError.microphonePermissionDenied
        }
    }
}

/// Builds tap blocks in a nonisolated context so the closure carries no actor isolation (an
/// actor-isolated closure invoked on the audio thread would trap under Swift 6 runtime checks).
enum MicrophoneTapFactory {
    static func install(on input: AVAudioInputNode, ring: StampedSampleRing) throws {
        #if compiler(>=6.4) && canImport(AVFAudio, _version: 794)
        if #available(macOS 27, *) {
            try input.installAudioTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, when in
                copy(buffer, when: when, ring: ring)
            }
            return
        }
        #endif
        input.installTap(onBus: 0, bufferSize: 1024, format: nil, block: makeTapBlock(ring: ring))
    }

    #if compiler(>=6.4) && canImport(AVFAudio, _version: 794)
    @available(macOS 27, *)
    static func copy(_ buffer: AVReadOnlyAudioPCMBuffer, when: AVAudioTime, ring: StampedSampleRing) {
        guard buffer.frameLength <= buffer.frameCapacity else { return }
        buffer.withUnsafeAudioBufferList { list in
            copy(list, frames: buffer.frameLength, format: buffer.format, when: when, ring: ring)
        }
    }
    #endif

    /// The tap block only copies samples into the preallocated ring and stamps the block's host
    /// time. No allocation, locks, logging or dispatch. (`installTap` blocks are not on the true
    /// real-time I/O thread, but we keep them minimal anyway.)
    static func makeTapBlock(ring: StampedSampleRing) -> AVAudioNodeTapBlock {
        return { buffer, when in
            let frames = Int(buffer.frameLength)
            guard frames <= Int(buffer.frameCapacity) else { return }
            copy(buffer.audioBufferList, frames: frames, format: buffer.format, when: when, ring: ring)
        }
    }

    static func copy(_ list: UnsafePointer<AudioBufferList>, frames: Int, format: AVAudioFormat, when: AVAudioTime, ring: StampedSampleRing) {
        let channels = Int(format.channelCount)
        guard frames > 0, frames <= Int(UInt32.max), format.commonFormat == .pcmFormatFloat32,
              StampedSampleRing.supports(rate: format.sampleRate, channels: channels) else { return }
        let interleaved = format.isInterleaved
        let total = frames * channels
        guard ring.canAccept(sampleCount: total) else {
            ring.dropBlock(sampleCount: total)
            return
        }
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        let width = interleaved ? channels : 1
        let count = frames * width
        guard buffers.count == (interleaved ? 1 : channels) else { return }
        for index in buffers.indices {
            let plane = buffers[index]
            guard plane.mNumberChannels == width, Int(plane.mDataByteSize) >= count * MemoryLayout<Float>.size,
                  let data = plane.mData, Int(bitPattern: data).isMultiple(of: MemoryLayout<Float>.alignment) else { return }
            ring.samples.stage(data.assumingMemoryBound(to: Float.self), count: count, offset: index * count)
        }
        let stamp = BlockStamp(
            hostTicks: when.isHostTimeValid ? when.hostTime : 0,
            sampleRate: format.sampleRate,
            frameCount: UInt32(frames),
            channelCount: UInt16(channels),
            flags: interleaved ? BlockStamp.interleavedFlag : 0
        )
        ring.commit(sampleCount: total, stamp: stamp)
    }
}

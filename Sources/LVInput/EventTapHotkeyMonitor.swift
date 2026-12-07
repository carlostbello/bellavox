import os
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import LVCore
import Synchronization

public enum HotkeyMonitorError: Error, Sendable, Equatable {
    case accessibilityNotTrusted
    case tapCreationFailed
    case alreadyRunning
}

/// Active `CGEventTap` (`.defaultTap`, session level, head insert) on a dedicated thread with
/// its own `CFRunLoop`. The C callback reaches this object through the `userInfo` pointer,
/// consults `HotkeyStateMachine` under a `Mutex`, yields intents on an `AsyncStream`, and
/// returns nil to swallow or the unretained event to pass.
///
/// Lifetime: `start` retains `self` once for the tap's `userInfo`; `stop` invalidates the tap,
/// stops and joins the run-loop thread, then releases that reference.
public final class EventTapHotkeyMonitor: HotkeyMonitoring, @unchecked Sendable {
    private let machine = Mutex(HotkeyStateMachine())
    private let clock: any HostClock
    /// Guards the run-time fields below (CF objects are not `Sendable`, so no `Mutex<Value>`).
    private let lock = NSLock()
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?
    private var thread: Thread?
    private var threadExited: DispatchSemaphore?
    private var continuation: AsyncStream<DictationIntent>.Continuation?
    private var retainedSelf: Unmanaged<EventTapHotkeyMonitor>?
    /// Diagnostics only: how often the system disabled the tap.
    private let disabledCount = Atomic<Int>(0)

    public init() {
        self.clock = SystemHostClock()
    }

    public init(clock: any HostClock) {
        self.clock = clock
    }

    deinit {
        // Reached only if `start` was never called or `stop` already ran (start retains self).
        teardown()
    }

    public var tapDisabledCount: Int { disabledCount.load(ordering: .relaxed) }

    // MARK: HotkeyMonitoring

    public func start(_ configuration: HotkeyConfiguration) throws -> AsyncStream<DictationIntent> {
        guard AXIsProcessTrusted() else { throw HotkeyMonitorError.accessibilityNotTrusted }
        lock.lock()
        let running = tap != nil
        lock.unlock()
        if running { throw HotkeyMonitorError.alreadyRunning }

        machine.withLock { $0 = HotkeyStateMachine(configuration: configuration) }
        let (stream, continuation) = AsyncStream<DictationIntent>.makeStream(bufferingPolicy: .unbounded)

        let mask: CGEventMask =
            (CGEventMask(1) << CGEventType.keyDown.rawValue) |
            (CGEventMask(1) << CGEventType.keyUp.rawValue) |
            (CGEventMask(1) << CGEventType.flagsChanged.rawValue) |
            (CGEventMask(1) << CGEventType.leftMouseDown.rawValue) |
            (CGEventMask(1) << CGEventType.rightMouseDown.rawValue) |
            (CGEventMask(1) << CGEventType.otherMouseDown.rawValue)
        let unmanaged = Unmanaged.passRetained(self)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: localVoiceEventTapCallback,
            userInfo: unmanaged.toOpaque()
        ) else {
            unmanaged.release()
            continuation.finish()
            throw HotkeyMonitorError.tapCreationFailed
        }

        let exited = DispatchSemaphore(value: 0)
        let ready = DispatchSemaphore(value: 0)
        let box = TapThreadBox(port: port)
        let thread = Thread { [weak self] in
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, box.port, 0)
            // Optional in the macOS 27 SDK overlay; a thread always has a current run loop.
            guard let loop = CFRunLoopGetCurrent() else {
                ready.signal()
                exited.signal()
                return
            }
            CFRunLoopAddSource(loop, source, .commonModes)
            CGEvent.tapEnable(tap: box.port, enable: true)
            self?.setRunLoop(loop)
            ready.signal()
            CFRunLoopRun()
            if let source { CFRunLoopRemoveSource(loop, source, .commonModes) }
            exited.signal()
        }
        thread.name = "app.localvoice.input.eventtap"
        thread.qualityOfService = .userInteractive

        lock.lock()
        self.tap = port
        self.thread = thread
        self.threadExited = exited
        self.continuation = continuation
        self.retainedSelf = unmanaged
        lock.unlock()

        thread.start()
        _ = ready.wait(timeout: .now() + 2)
        LVLog.input.info("event tap started")
        return stream
    }

    public func update(_ configuration: HotkeyConfiguration) {
        machine.withLock { $0.update(configuration) }
    }

    public func setPickerVisible(_ visible: Bool) {
        machine.withLock { $0.pickerVisible = visible }
    }

    public func sessionEnded() {
        machine.withLock { $0.sessionEnded() }
    }

    public func finalizingEnded() {
        machine.withLock { $0.finalizingEnded() }
    }

    public func stop() {
        teardown()
        LVLog.input.info("event tap stopped")
    }

    // MARK: Callback path (event-tap thread)

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            _ = disabledCount.add(1, ordering: .relaxed)
            lock.lock()
            let port = tap
            lock.unlock()
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            let decision = machine.withLock { $0.handle(HotkeyEvent(kind: .tapDisabled, time: clock.now())) }
            yield(decision.intents)
            return Unmanaged.passUnretained(event)
        }

        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            let decision = machine.withLock { $0.handle(HotkeyEvent(kind: .mouseDown, time: clock.now())) }
            yield(decision.intents)
            return Unmanaged.passUnretained(event)
        }

        // Never react to our own synthesized events (e.g. the guarded Cmd+V).
        if event.getIntegerValueField(.eventSourceUserData) == SyntheticEventTag.value {
            return Unmanaged.passUnretained(event)
        }

        let kind: HotkeyEvent.Kind
        switch type {
        case .keyDown: kind = .keyDown
        case .keyUp: kind = .keyUp
        case .flagsChanged: kind = .flagsChanged
        default: return Unmanaged.passUnretained(event)
        }

        let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let modifiers = KeyModifiers(cgEventFlags: event.flags.rawValue)
        // Secure input matters only for the Space decision; avoid the call otherwise.
        let secure = (kind == .keyDown && keyCode == KeyCode.space) ? IsSecureEventInputEnabled() : false
        // Host time is taken now rather than from `event.timestamp`, whose unit differs across
        // macOS versions/architectures; tap latency is sub-millisecond.
        let hotkeyEvent = HotkeyEvent(kind: kind, keyCode: keyCode, modifiers: modifiers, isAutorepeat: isAutorepeat, time: clock.now(), secureInputEnabled: secure)

        let decision = machine.withLock { $0.handle(hotkeyEvent) }
        yield(decision.intents)
        return decision.swallow ? nil : Unmanaged.passUnretained(event)
    }

    // MARK: Private

    private func yield(_ intents: [DictationIntent]) {
        guard !intents.isEmpty else { return }
        lock.lock()
        let continuation = self.continuation
        lock.unlock()
        for intent in intents { continuation?.yield(intent) }
    }

    private func setRunLoop(_ loop: CFRunLoop) {
        lock.lock()
        runLoop = loop
        lock.unlock()
    }

    private func teardown() {
        lock.lock()
        let port = tap
        let loop = runLoop
        let exited = threadExited
        let continuation = self.continuation
        let retained = retainedSelf
        tap = nil
        runLoop = nil
        thread = nil
        threadExited = nil
        self.continuation = nil
        retainedSelf = nil
        lock.unlock()

        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let loop { CFRunLoopStop(loop) }
        if let exited { _ = exited.wait(timeout: .now() + 2) }
        continuation?.finish()
        machine.withLock { $0.sessionEnded() }
        // Balance `passRetained` from `start` only after the callback thread is gone.
        retained?.release()
    }
}

/// Carries the tap port into the run-loop thread's `@Sendable` closure.
private final class TapThreadBox: @unchecked Sendable {
    let port: CFMachPort
    init(port: CFMachPort) { self.port = port }
}

/// Non-capturing C callback. `userInfo` is the retained `EventTapHotkeyMonitor`.
private func localVoiceEventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let monitor = Unmanaged<EventTapHotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
    return monitor.handle(type: type, event: event)
}

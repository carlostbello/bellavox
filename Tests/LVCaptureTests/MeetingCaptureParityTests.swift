import CoreAudio
import Foundation
import LVCore
import LVTestSupport
import Synchronization
import Testing
@testable import LVCapture

@Suite struct SystemAudioScopeTests {
    @Test func scopeIsCodableAndEquatable() throws {
        let scopes: [SystemAudioScope] = [.everything, .processes([101, 202]), .device(uid: "BuiltInSpeakerDevice"), .application(bundleID: "test.meeting")]
        let data = try JSONEncoder().encode(scopes)
        let decoded = try JSONDecoder().decode([SystemAudioScope].self, from: data)
        #expect(decoded == scopes)
        #expect(SystemAudioScope.everything != .processes([]))
        #expect(SystemAudioScope.everything.followsDefaultOutput)
        #expect(SystemAudioScope.processes([1]).followsDefaultOutput)
        #expect(!SystemAudioScope.device(uid: "x").followsDefaultOutput)
    }

    @Test func applicationUsesOnlyResolvedObjectsAndFailsClosed() throws {
        let scope = SystemAudioScope.application(bundleID: "test.meeting")
        let plan = try SystemTapPlan.make(
            scope: scope, ownProcess: 7, defaultOutputUID: "out",
            applicationProcesses: { bundleID in
                #expect(bundleID == "test.meeting")
                return [9, 8, 7, 9, unknownAudioObject]
            },
            resolve: { _ in 42 }
        )
        #expect(plan == SystemTapPlan(kind: .mixdown([8, 9]), clockDeviceUID: "out"))
        #expect(!plan.makeDescription().isExclusive)

        #expect(throws: CaptureError.tapCreationFailed(status: SystemTapPlan.noProcessStatus)) {
            try SystemTapPlan.make(scope: scope, ownProcess: 7, defaultOutputUID: "out",
                                   applicationProcesses: { _ in [7, unknownAudioObject] },
                                   resolve: { _ in 42 })
        }
        #expect(throws: CaptureError.tapCreationFailed(status: SystemTapPlan.noProcessStatus)) {
            try SystemTapPlan.make(scope: .application(bundleID: ""), ownProcess: nil, defaultOutputUID: "out",
                                   applicationProcesses: { _ in [9] }, resolve: { _ in 42 })
        }
    }

    @Test func everythingExcludesOwnProcessAndClocksFromDefaultOutput() throws {
        let plan = try SystemTapPlan.make(scope: .everything, ownPID: 10, ownProcess: 77, defaultOutputUID: "out") { _ in nil }
        #expect(plan == SystemTapPlan(kind: .globalExcluding([77]), clockDeviceUID: "out"))
        let noOwn = try SystemTapPlan.make(scope: .everything, ownPID: 10, ownProcess: nil, defaultOutputUID: nil) { _ in nil }
        #expect(noOwn == SystemTapPlan(kind: .globalExcluding([]), clockDeviceUID: nil))
    }

    @Test func processesResolveSkippingSelfUnknownAndDuplicates() throws {
        let table: [pid_t: AudioObjectID] = [100: 500, 101: 501, 102: 500, 10: 999]
        let plan = try SystemTapPlan.make(
            scope: .processes([100, 0, -4, 10, 101, 102, 103]),
            ownPID: 10, ownProcess: 999, defaultOutputUID: "out"
        ) { table[$0] }
        #expect(plan == SystemTapPlan(kind: .mixdown([500, 501]), clockDeviceUID: "out"))
    }

    @Test func processesWithoutAudioObjectsFail() {
        #expect(throws: CaptureError.tapCreationFailed(status: SystemTapPlan.noProcessStatus)) {
            try SystemTapPlan.make(scope: .processes([123]), ownPID: 10, ownProcess: nil, defaultOutputUID: "out") { _ in nil }
        }
        #expect(throws: CaptureError.tapCreationFailed(status: SystemTapPlan.noProcessStatus)) {
            try SystemTapPlan.make(scope: .processes([]), ownPID: 10, ownProcess: nil, defaultOutputUID: "out") { _ in 1 }
        }
    }

    @Test func deviceScopeTapsAndClocksFromThatDevice() throws {
        let plan = try SystemTapPlan.make(scope: .device(uid: "usb-dac"), ownPID: 10, ownProcess: 77, defaultOutputUID: "out") { _ in nil }
        #expect(plan == SystemTapPlan(kind: .deviceExcluding([77], uid: "usb-dac"), clockDeviceUID: "usb-dac"))
        #expect(throws: CaptureError.tapCreationFailed(status: SystemTapPlan.badDeviceStatus)) {
            try SystemTapPlan.make(scope: .device(uid: ""), ownPID: 10, ownProcess: nil, defaultOutputUID: "out") { _ in nil }
        }
    }

    @Test func tapDescriptionsMatchPlans() {
        let global = SystemTapPlan(kind: .globalExcluding([5]), clockDeviceUID: nil).makeDescription()
        #expect(global.isExclusive)
        #expect(global.processes == [5])
        let mix = SystemTapPlan(kind: .mixdown([6, 7]), clockDeviceUID: nil).makeDescription()
        #expect(!mix.isExclusive)
        #expect(mix.processes == [6, 7])
        let device = SystemTapPlan(kind: .deviceExcluding([], uid: "dev"), clockDeviceUID: "dev").makeDescription()
        #expect(device.isExclusive)
        #expect(device.deviceUID == "dev")
        #expect(device.stream == 0)
    }
}

@Suite struct DigitalSilenceMonitorTests {
    private let second = [Float](repeating: 0, count: 16_000)

    @Test func firesAfterSustainedSilenceAndBacksOff() {
        var monitor = DigitalSilenceMonitor(policy: .init(silenceSeconds: 2, maxIntervalSeconds: 5))
        var fired: [Int] = []
        for s in 1...20 where monitor.observe(second) { fired.append(s) }
        // 2 s, then +4 s, then +5 s (capped), +5 s ...
        #expect(fired == [2, 6, 11, 16])
        #expect(monitor.refreshCount == 4)
        #expect(monitor.currentInterval == 5)
    }

    @Test func signalResetsSilenceAndBackoff() {
        var monitor = DigitalSilenceMonitor(policy: .init(silenceSeconds: 2, maxIntervalSeconds: 60))
        let a = monitor.observe(second)
        let b = monitor.observe(second)
        #expect(!a && b)
        #expect(monitor.currentInterval == 4)
        let c = monitor.observe([0, 0.2, 0])
        #expect(!c)
        #expect(monitor.silentSeconds == 0)
        #expect(monitor.currentInterval == 2)
        // Sub-floor noise still counts as digital silence; NaN never counts as signal.
        let d = monitor.observe([Float](repeating: 1e-6, count: 16_000))
        let e = monitor.observe([Float](repeating: .nan, count: 16_000))
        #expect(!d && e)
    }

    @Test func disabledPolicyNeverFires() {
        var monitor = DigitalSilenceMonitor(policy: .disabled)
        var fired = false
        for _ in 0..<100 { fired = fired || monitor.observe(second) }
        fired = fired || monitor.observe([])
        #expect(!fired)
    }

    @Test func policyClampsNonsense() {
        let policy = DigitalSilenceMonitor.Policy(silenceSeconds: -1, maxIntervalSeconds: 0, floor: -3)
        #expect(policy.silenceSeconds == 0.1)
        #expect(policy.maxIntervalSeconds == 0.1)
        #expect(policy.floor == 0)
    }
}

@Suite struct MeetingMuteGateTests {
    let origin = HostTime(nanos: 100_000_000_000)

    @Test func silencesOnlyTheMutedSpanInPlace() {
        let samples = [Float](repeating: 0.5, count: 1_600) // 100 ms
        let interval = MuteInterval(start: origin.adding(seconds: 0.025), end: origin.adding(seconds: 0.050))
        let out = MeetingMuteGate.silence(samples, start: origin, intervals: [interval])
        #expect(out.count == samples.count) // timeline preserved: nothing is removed
        #expect(out[0..<400].allSatisfy { $0 == 0.5 })
        #expect(out[400..<800].allSatisfy { $0 == 0 })
        #expect(out[800...].allSatisfy { $0 == 0.5 })
        #expect(MeetingMuteGate.silence(samples, start: origin, intervals: []) == samples)
    }

    @Test func toggleStateRangesAndReset() {
        let gate = MeetingMuteGate()
        #expect(!gate.isMuted)
        #expect(!gate.setMuted(false, at: origin))         // already unmuted
        #expect(gate.setMuted(true, at: origin))
        #expect(!gate.setMuted(true, at: origin.adding(seconds: 1))) // already muted
        #expect(gate.isMuted)
        #expect(gate.ranges(closingAt: origin.adding(seconds: 2)) == [MuteRange(start: origin, end: origin.adding(seconds: 2))])
        #expect(gate.setMuted(false, at: origin.adding(seconds: 3)))
        #expect(!gate.isMuted)
        #expect(gate.intervals == [MuteInterval(start: origin, end: origin.adding(seconds: 3))])
        gate.reset()
        #expect(gate.intervals.isEmpty)
    }

    @Test func openMuteSilencesEverythingAfterItAcrossChunks() {
        let clock = ManualClock(start: origin.adding(seconds: 0.010))
        let gate = MeetingMuteGate()
        gate.setMuted(true, clock: clock) // mute at origin + 10 ms
        let first = gate.apply([Float](repeating: 1, count: 320), start: origin)                 // 0–20 ms
        let second = gate.apply([Float](repeating: 1, count: 320), start: origin.adding(seconds: 0.020))
        #expect(first[0..<160].allSatisfy { $0 == 1 })
        #expect(first[160...].allSatisfy { $0 == 0 })
        #expect(second.allSatisfy { $0 == 0 })
    }

    @Test func concurrentTogglesAreSafe() async {
        let gate = MeetingMuteGate()
        let clock = ManualClock()
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<200 {
                group.addTask {
                    gate.setMuted(i % 2 == 0, clock: clock)
                    _ = gate.apply([1, 1, 1], start: clock.now())
                }
            }
        }
        // Intervals never overlap and only the last can be open.
        let intervals = gate.intervals
        #expect(intervals.dropLast().allSatisfy { !$0.isOpen })
    }
}

/// Drives `MeetingSourcePipeline` with stamped 16 kHz blocks (pass-through resampler, so output
/// samples map 1:1 to input frames).
@Suite struct MeetingSourcePipelineParityTests {
    let origin = HostTime(nanos: 200_000_000_000)

    private func push(_ ring: StampedSampleRing, value: Float, blocks: Int, from start: HostTime) {
        let block = [Float](repeating: value, count: 160)
        for k in 0..<blocks {
            let host = start.adding(seconds: Double(k) * 0.010)
            block.withUnsafeBufferPointer { ring.samples.stage($0.baseAddress!, count: 160) }
            ring.commit(sampleCount: 160, stamp: BlockStamp(hostTicks: host.machTicks, sampleRate: 16_000, frameCount: 160, channelCount: 1))
        }
    }

    private func collect(_ stream: AsyncStream<SourcedCaptureEvent>) async -> [Float] {
        var samples: [Float] = []
        for await event in stream {
            if case .audio(let chunk) = event.event { samples += chunk.samples }
        }
        return samples
    }

    @Test func exclusionKeepsManualMuteAndIgnoresStaleReleases() async {
        let (stream, sink) = MeetingEventSink.make()
        let exclusion = DictationExclusion()
        let manual = MeetingMuteGate()
        let gate = exclusion.newMeeting(at: origin)
        let pipeline = MeetingSourcePipeline(source: .microphone, sink: sink, clock: ManualClock(start: origin),
                                             muteGate: manual, exclusion: gate)
        let first = JobID(), next = JobID()
        exclusion.begin(first, at: origin.adding(seconds: 0.02))
        exclusion.begin(next, at: origin.adding(seconds: 0.04))
        exclusion.end(first, at: origin.adding(seconds: 0.05))
        exclusion.end(first, at: origin.adding(seconds: 0.06))
        #expect(gate.isMuted)
        manual.setMuted(true, at: origin.adding(seconds: 0.08))
        exclusion.end(next, at: origin.adding(seconds: 0.12))
        #expect(manual.isMuted && !gate.isMuted)
        manual.setMuted(false, at: origin.adding(seconds: 0.15))
        let ring = StampedSampleRing(sampleCapacity: 16_384, blockCapacity: 64)
        push(ring, value: 0.5, blocks: 20, from: origin)
        await pipeline.attach(ring)
        await pipeline.stop()
        sink.finish()
        let samples = await collect(stream)
        #expect(samples.count == 3_200)
        #expect(samples[0..<320].allSatisfy { $0 == 0.5 })
        #expect(samples[320..<2_400].allSatisfy { $0 == 0 })
        #expect(samples[2_400...].allSatisfy { $0 == 0.5 })
    }

    @Test func meetingJoiningAnActiveDictationStartsIsolated() {
        let exclusion = DictationExclusion()
        let job = JobID()
        exclusion.begin(job, at: origin)
        let joined = exclusion.newMeeting(at: origin.adding(seconds: 1))
        #expect(joined.isMuted)
        exclusion.end(job, at: origin.adding(seconds: 2))
        #expect(!joined.isMuted)
        #expect(exclusion.newMeeting(at: origin.adding(seconds: 3)).intervals.isEmpty)
    }

    @Test func micMuteSilencesSamplesWhileTimelineContinues() async {
        let (stream, sink) = MeetingEventSink.make()
        let gate = MeetingMuteGate()
        let pipeline = MeetingSourcePipeline(source: .microphone, sink: sink, clock: ManualClock(start: origin), muteGate: gate)
        let ring = StampedSampleRing(sampleCapacity: 16_384, blockCapacity: 64)
        push(ring, value: 0.5, blocks: 20, from: origin) // 200 ms
        gate.setMuted(true, at: origin.adding(seconds: 0.050))
        gate.setMuted(false, at: origin.adding(seconds: 0.120))
        await pipeline.attach(ring)
        await pipeline.stop()
        sink.finish()
        let samples = await collect(stream)
        #expect(samples.count == 3_200)
        #expect(samples[0..<800].allSatisfy { $0 == 0.5 })
        #expect(samples[800..<1_920].allSatisfy { $0 == 0 })
        #expect(samples[1_920...].allSatisfy { $0 == 0.5 })
    }

    @Test func sustainedSilenceInvokesRefreshHandler() async {
        let (stream, sink) = MeetingEventSink.make()
        let calls = Mutex(0)
        let pipeline = MeetingSourcePipeline(
            source: .systemAudio, sink: sink, clock: ManualClock(start: origin),
            silencePolicy: .init(silenceSeconds: 0.1, maxIntervalSeconds: 10),
            onSustainedSilence: { calls.withLock { $0 += 1 } }
        )
        let ring = StampedSampleRing(sampleCapacity: 16_384, blockCapacity: 64)
        push(ring, value: 0, blocks: 30, from: origin) // 300 ms of zeros: fires at 0.1 s and 0.3 s
        await pipeline.attach(ring)
        await pipeline.stop()
        sink.finish()
        let samples = await collect(stream)
        #expect(samples.count == 4_800)
        let count = calls.withLock { $0 }
        #expect(count == 2)
    }

    @Test func attachAfterStopIsInert() async {
        let (stream, sink) = MeetingEventSink.make()
        let pipeline = MeetingSourcePipeline(source: .systemAudio, sink: sink, clock: ManualClock(start: origin))
        await pipeline.stop()
        let ring = StampedSampleRing(sampleCapacity: 4_096, blockCapacity: 8)
        push(ring, value: 0.3, blocks: 2, from: origin)
        await pipeline.attach(ring) // a late restart must not revive the drain timer
        try? await Task.sleep(for: .milliseconds(40))
        sink.finish()
        #expect(await collect(stream).isEmpty)
    }
}

@Suite struct MeetingCaptureEngineParityTests {
    @Test func defaultsAreBackwardCompatible() async {
        let engine = MeetingCaptureEngine()
        #expect(await engine.systemAudioScope == .everything)
        #expect(await engine.silenceRefreshPolicy == DigitalSilenceMonitor.Policy())
        let clocked = MeetingCaptureEngine(clock: ManualClock())
        #expect(await clocked.systemAudioScope == .everything)
    }

    @Test func scopeChangesWhileIdleAreStored() async {
        let engine = MeetingCaptureEngine(clock: ManualClock(), systemAudioScope: .processes([42]), silenceRefresh: .disabled)
        #expect(await engine.systemAudioScope == .processes([42]))
        await engine.setSystemAudioScope(.device(uid: "dac"))
        #expect(await engine.systemAudioScope == .device(uid: "dac"))
        await engine.refreshSystemAudio() // nothing running: no-op
        #expect(await engine.systemTapRefreshCount == 0)
    }

    @Test func micMuteStateAndRanges() async {
        let clock = ManualClock()
        let engine = MeetingCaptureEngine(clock: clock, systemAudioScope: .everything)
        let start = clock.now()
        await engine.setMicMuted(true)
        #expect(await engine.isMicMuted)
        clock.advance(seconds: 2)
        await engine.setMicMuted(false)
        #expect(await !engine.isMicMuted)
        #expect(await engine.micMuteRanges() == [MuteRange(start: start, end: start.adding(seconds: 2))])
        await engine.setMicMuted(true, at: start.adding(seconds: 5))
        #expect(await engine.isMicMuted)
        // The engine is usable through the LVCore capability protocol.
        let muting: any MeetingMicrophoneMuting = engine
        await muting.setMicMuted(false)
        #expect(await !engine.isMicMuted)
    }

    @Test func applicationScopeCannotWidenDuringASession() async throws {
        let application = SystemAudioScope.application(bundleID: "test.meeting")
        let engine = MeetingCaptureEngine(clock: ManualClock(), systemAudioScope: application)
        // Exercise the session boundary without starting microphone or system audio hardware.
        let stream = try await engine.start(sources: [])
        #expect(await !engine.setSystemAudioScope(.everything))
        #expect(await engine.systemAudioScope == application)
        await engine.stop()
        #expect(await engine.setSystemAudioScope(.everything))
        withExtendedLifetime(stream) {}
    }
}

import CryptoKit
import Foundation
import LVCore
import Testing
@testable import LVCapture

// SIMULATED bridge events (no browser involved). The production path from the extension to
// the app is: Chrome native messaging frames -> CallBridgeNativeHost -> CallBridgeEnvelope
// (string) -> CallBridgeEnvelope.decode -> CallExitBinder; `Harness` runs every event through
// that same encode/frame/decode path.

private let callA = "aaaaaaaaaaaaaaaa"
private let callB = "bbbbbbbbbbbbbbbb"
private let ext = "eeeeeeeeeeeeeeee"

private final class Harness {
    var binder = CallExitBinder(livenessTimeout: 15)
    var host = CallBridgeNativeHost(bridge: "bridge0000000001")
    var now: Double = 100
    /// Wall clock in ms (the extension's `at` and the app's recording start share it).
    var wall: Double = 1_800_000_000_000
    /// What the extension tracks (non-terminal sessions), to send a heartbeat after every
    /// delta exactly like background.js does.
    var tracked: [String: (seq: Int, phase: CallBridgePhase)] = [:]
    var autoHeartbeat = true

    init(enabled: Bool = true) {
        binder.setEnabled(enabled)
    }

    func startRecording(_ id: MeetingID) {
        wall += 1
        binder.recordingStarted(id, at: wall)
    }

    /// Frames `message` like Chrome would, runs it through the host core and the envelope
    /// string round trip, then into the binder.
    func send(_ message: CallBridgeMessage, advance: Double = 1) -> [CallExitBinder.Decision] {
        now += advance
        wall += advance * 1000
        let frame = NativeMessageFramer.frame(message.encoded())
        var decisions: [CallExitBinder.Decision] = []
        for envelope in try! host.consume(frame) {
            let wire = CallBridgeEnvelope.decode(envelope.encoded())!
            decisions += binder.receive(wire, at: now)
        }
        return decisions
    }

    /// A phase delta stamped now (or at `observedAt`), followed (like the extension) by a
    /// heartbeat of everything still tracked.
    func call(_ id: String, _ seq: Int, _ phase: CallBridgePhase, observedAt: Double? = nil) -> [CallExitBinder.Decision] {
        var decisions = send(.call(id: id, seq: seq, phase: phase, provider: .googleMeet, at: observedAt ?? wall + 1000))
        if seq > (tracked[id]?.seq ?? -1) {
            if phase.isConfirmedExit { tracked[id] = nil } else { tracked[id] = (seq, phase) }
        }
        if autoHeartbeat, !tracked.isEmpty {
            decisions += heartbeat(tracked.map { ($0.key, $0.value.seq, $0.value.phase) }.sorted { $0.0 < $1.0 })
        }
        return decisions
    }

    func heartbeat(_ calls: [(String, Int, CallBridgePhase)], observedAt: Double? = nil) -> [CallExitBinder.Decision] {
        send(.heartbeat(extensionInstance: ext, calls: calls.map { .init(id: $0.0, seq: $0.1, phase: $0.2) }, at: observedAt ?? wall + 1000))
    }

    func disconnect() -> [CallExitBinder.Decision] {
        now += 1
        guard let last = host.finish() else { return [] }
        return binder.receive(CallBridgeEnvelope.decode(last.encoded())!, at: now)
    }

    /// A fresh native-host process (Chrome relaunched the host after a worker restart).
    func newHostProcess(_ id: String = "bridge0000000002") {
        host = CallBridgeNativeHost(bridge: id)
    }
}

@Suite struct CallExitBinderTests {
    // MARK: Confirmed exits

    @Test func explicitLeaveWithTabStillOpenStopsTheBoundRecordingOnce() {
        let h = Harness()
        let rec = MeetingID()
        #expect(h.call(callA, 1, .inCall).isEmpty)
        h.startRecording(rec)
        #expect(h.binder.status == .bound)
        #expect(h.call(callA, 2, .left) == [.stop(rec, .leftCall)])
        #expect(h.binder.status == .stopping(.leftCall))
        // Duplicate / replayed exit and later events do nothing.
        #expect(h.call(callA, 2, .left).isEmpty)
        #expect(h.call(callA, 3, .tabClosed).isEmpty)
    }

    @Test func boundTabClosedStops() {
        let h = Harness()
        let rec = MeetingID()
        h.startRecording(rec)
        #expect(h.binder.status == .integrationUnavailable)
        _ = h.call(callA, 1, .inCall) // joined after pressing Start
        #expect(h.binder.status == .bound)
        #expect(h.call(callA, 2, .tabClosed) == [.stop(rec, .tabClosed)])
    }

    @Test func boundTabNavigatedAwayStops() {
        let h = Harness()
        let rec = MeetingID()
        _ = h.call(callA, 1, .inCall)
        h.startRecording(rec)
        #expect(h.call(callA, 2, .navigatedAway) == [.stop(rec, .navigatedAway)])
    }

    @Test func unrelatedTabCloseOrLeaveIsIgnored() {
        let h = Harness()
        let rec = MeetingID()
        _ = h.call(callA, 1, .inCall)
        h.startRecording(rec)
        // A call that ended before being seen in progress, and an unknown call id.
        #expect(h.call(callB, 5, .tabClosed).isEmpty)
        #expect(h.call("cccccccccccccccc", 1, .left).isEmpty)
        #expect(h.binder.status == .bound)
    }

    @Test func secondCallJoiningAfterBindingDoesNotStealTheBinding() {
        let h = Harness()
        let rec = MeetingID()
        _ = h.call(callA, 1, .inCall)
        h.startRecording(rec)
        _ = h.call(callB, 1, .inCall)
        #expect(h.call(callB, 2, .left).isEmpty)
        #expect(h.binder.status == .bound)
        #expect(h.call(callA, 2, .left) == [.stop(rec, .leftCall)])
    }

    // MARK: Never an exit

    @Test func silentMutedOrQuietMeetingNeverStops() {
        let h = Harness()
        let rec = MeetingID()
        _ = h.call(callA, 1, .inCall)
        h.startRecording(rec)
        // Two hours of heartbeats with the call in progress: no audio input exists in this
        // path at all, so silence and mute can't matter.
        for _ in 0..<(2 * 60 * 60 / 5) {
            #expect(h.heartbeat([(callA, 1, .inCall)]).isEmpty, "a quiet call must never stop")
            h.now += 4
            h.binder.tick(now: h.now)
        }
        #expect(h.binder.status == .bound)
    }

    @Test func reconnectIsAmbiguousThenClears() {
        let h = Harness()
        let rec = MeetingID()
        _ = h.call(callA, 1, .inCall)
        h.startRecording(rec)
        #expect(h.call(callA, 2, .uiGone).isEmpty)
        #expect(h.binder.status == .ambiguous(.callUIGone))
        #expect(h.call(callA, 3, .inCall).isEmpty)
        #expect(h.binder.status == .bound)
        // Reload: back in the lobby is a reminder, not a stop.
        #expect(h.call(callA, 4, .lobby).isEmpty)
        #expect(h.binder.status == .ambiguous(.backInLobby))
    }

    @Test func browserQuitOrBridgeLossIsAmbiguousNotAStop() {
        let h = Harness()
        let rec = MeetingID()
        _ = h.call(callA, 1, .inCall)
        h.startRecording(rec)
        #expect(h.disconnect().isEmpty)
        #expect(h.binder.status == .ambiguous(.bridgeDisconnected))
        // Worker restart: new host process, same call id and seq, still in the call.
        h.newHostProcess()
        #expect(h.heartbeat([(callA, 1, .inCall)]).isEmpty)
        #expect(h.binder.status == .bound)
        // And it can still be stopped by a real exit afterwards.
        #expect(h.call(callA, 2, .tabClosed) == [.stop(rec, .tabClosed)])
    }

    @Test func silentBridgeIsAmbiguous() {
        let h = Harness()
        let rec = MeetingID()
        _ = h.call(callA, 1, .inCall)
        h.startRecording(rec)
        h.binder.tick(now: h.now + 16)
        #expect(h.binder.status == .ambiguous(.bridgeSilent))
    }

    @Test func boundCallMissingFromHeartbeatIsAmbiguous() {
        let h = Harness()
        let rec = MeetingID()
        _ = h.call(callA, 1, .inCall)
        h.startRecording(rec)
        #expect(h.heartbeat([]).isEmpty)
        #expect(h.binder.status == .ambiguous(.callNoLongerReported))
    }

    // MARK: Stale, duplicate, out of order

    @Test func staleOrDuplicateEventsAreDropped() {
        let h = Harness()
        let rec = MeetingID()
        _ = h.call(callA, 3, .inCall)
        h.startRecording(rec)
        // Older seqs (replayed after a worker restart) can't change state or stop.
        #expect(h.call(callA, 2, .uiGone).isEmpty)
        #expect(h.binder.status == .bound)
        // Same seq, contradictory phase: dropped.
        #expect(h.call(callA, 3, .uiGone).isEmpty)
        #expect(h.binder.status == .bound)
        // Duplicate host frames (same hostSeq) are dropped before reaching the call logic.
        let env = CallBridgeEnvelope(bridge: h.host.bridge, hostSeq: 1, body: .message(.call(id: callA, seq: 9, phase: .left, provider: .googleMeet, at: h.wall + 1)))
        let replayed = h.binder.receive(env, at: h.now)
        #expect(replayed.isEmpty)
        #expect(h.binder.status == .bound)
    }

    @Test func staleExitAfterAppRestartCannotStopANewRecording() {
        // App restarted: fresh binder. The extension replays the end of a call from before the
        // restart, then the user starts a new recording.
        let h = Harness()
        #expect(h.call(callA, 7, .left).isEmpty)
        let rec = MeetingID()
        h.startRecording(rec)
        #expect(h.binder.status == .integrationUnavailable || h.binder.status == .waitingForCall)
        // An even older non-terminal replay for that ended call can't resurrect or bind it.
        #expect(h.call(callA, 6, .inCall).isEmpty)
        #expect(h.binder.status != .bound)
    }

    @Test func exitFromAPreviousRecordingDoesNotStopTheNextOne() {
        let h = Harness()
        let first = MeetingID()
        _ = h.call(callA, 1, .inCall)
        h.startRecording(first)
        h.binder.recordingEnded() // manual stop
        let second = MeetingID()
        h.startRecording(second) // still in the same call: binds again
        #expect(h.call(callA, 2, .left) == [.stop(second, .leftCall)])
        // A new recording after that call ended is not bound to it.
        h.binder.recordingEnded()
        let third = MeetingID()
        h.startRecording(third)
        #expect(h.call(callA, 3, .tabClosed).isEmpty)
        #expect(h.binder.status != .bound)
    }

    // MARK: Review regressions

    @Test func delayedExitObservedBeforeTheRecordingStartedCannotStopIt() {
        // A is in a call; recording 1 stops manually; the user leaves A while idle but that
        // notification is delayed until after recording 2 started (and bound the cached A).
        let h = Harness()
        _ = h.call(callA, 1, .inCall)
        let first = MeetingID()
        h.startRecording(first)
        h.binder.recordingEnded()
        let leftAt = h.wall + 500 // observed while idle
        h.wall += 2000
        let second = MeetingID()
        h.startRecording(second)
        #expect(h.binder.status == .bound)
        #expect(h.call(callA, 2, .left, observedAt: leftAt).isEmpty, "a pre-start exit must not stop the new recording")
        #expect(h.binder.status != .bound, "that call is over; nothing is bound")
    }

    @Test func bufferedReplayAfterAppRestartCannotStopANewRecording() {
        // Fresh binder (app restarted). Old inCall/left for A are delivered after a recording
        // started, both observed before it.
        let h = Harness()
        let oldIn = h.wall - 60_000, oldLeft = h.wall - 30_000
        let rec = MeetingID()
        h.startRecording(rec)
        #expect(h.call(callA, 1, .inCall, observedAt: oldIn).isEmpty)
        #expect(h.call(callA, 2, .left, observedAt: oldLeft).isEmpty)
    }

    @Test func aDeltaBeforeTheFirstSnapshotCannotBindPastAnUnknownCall() {
        // B was already in a call when the app started listening; A joins. The extension sends
        // A's delta and then the heartbeat listing A and B.
        let h = Harness()
        h.autoHeartbeat = false
        let rec = MeetingID()
        h.startRecording(rec)
        _ = h.call(callA, 1, .inCall)
        #expect(h.binder.status != .bound, "no binding on a lone delta")
        _ = h.heartbeat([(callA, 1, .inCall), (callB, 3, .inCall)])
        #expect(h.binder.status == .conflict)
        #expect(h.call(callA, 2, .left).isEmpty)
    }

    // MARK: Conflicts, consent, availability

    @Test func twoCallsInProgressMakesTheRecordingManualOnly() {
        let h = Harness()
        _ = h.call(callA, 1, .inCall)
        _ = h.call(callB, 1, .inCall)
        let rec = MeetingID()
        h.startRecording(rec)
        #expect(h.binder.status == .conflict)
        #expect(h.call(callA, 2, .left).isEmpty)
        // Sticky: even with one call left, we can't know which one was recorded.
        #expect(h.call(callB, 2, .tabClosed).isEmpty)
        #expect(h.binder.status == .conflict)
    }

    @Test func conflictWhileWaitingIsManualOnly() {
        let h = Harness()
        let rec = MeetingID()
        h.startRecording(rec)
        _ = h.heartbeat([(callA, 1, .inCall), (callB, 1, .inCall)])
        #expect(h.binder.status == .conflict)
    }

    @Test func withoutConsentNothingBindsOrStops() {
        let h = Harness(enabled: false)
        let rec = MeetingID()
        _ = h.call(callA, 1, .inCall)
        h.startRecording(rec)
        #expect(h.binder.status == .disabled)
        #expect(h.call(callA, 2, .left).isEmpty)
    }

    @Test func turningItOffMidRecordingDropsTheBinding() {
        let h = Harness()
        let rec = MeetingID()
        _ = h.call(callA, 1, .inCall)
        h.startRecording(rec)
        h.binder.setEnabled(false)
        #expect(h.call(callA, 2, .left).isEmpty)
    }

    @Test func noBridgeMeansIntegrationUnavailable() {
        var binder = CallExitBinder()
        binder.setEnabled(true)
        binder.recordingStarted(MeetingID(), at: 1)
        #expect(binder.status == .integrationUnavailable)
    }

    @Test func callFromADisconnectedBridgeIsNotBindable() {
        let h = Harness()
        _ = h.call(callA, 1, .inCall)
        _ = h.disconnect()
        h.startRecording(MeetingID())
        #expect(h.binder.status == .integrationUnavailable)
    }

    // MARK: Races

    @Test func manualStopRacingExitStopsOnlyOnce() {
        let h = Harness()
        var gate = MeetingStopGate()
        let rec = MeetingID()
        _ = h.call(callA, 1, .inCall)
        h.startRecording(rec)
        // Manual Stop wins the race: it ends the recording scope first.
        do { let owned = gate.begin(rec); #expect(owned) }
        h.binder.recordingEnded()
        #expect(h.call(callA, 2, .left).isEmpty, "exit after manual stop must not stop again")
        // Even if the exit decision had been produced, the gate refuses a second stop.
        do { let owned = gate.begin(rec); #expect(!owned) }
        gate.end(rec)
        do { let owned = gate.begin(rec); #expect(!owned, "a finished recording is never stopped/finalized twice") }
    }

    @Test func exitWinningTheRaceBlocksTheManualStop() {
        let h = Harness()
        var gate = MeetingStopGate()
        let rec = MeetingID()
        _ = h.call(callA, 1, .inCall)
        h.startRecording(rec)
        let decisions = h.call(callA, 2, .tabClosed)
        #expect(decisions == [.stop(rec, .tabClosed)])
        do { let owned = gate.begin(rec); #expect(owned) }
        do { let owned = gate.begin(rec); #expect(!owned) }
        gate.abandon(rec) // e.g. session stop threw: a retry is allowed
        do { let owned = gate.begin(rec); #expect(owned) }
    }
}

@Suite struct CallBridgeProtocolTests {
    @Test func rejectsUnknownFieldsUrlsAndBadIdentifiers() {
        let withURL = #"{"v":1,"type":"call","call":"aaaaaaaaaaaaaaaa","seq":1,"phase":"inCall","url":"https://meet.google.com/abc-defg-hij","at":1800000000000}"#
        #expect(throws: CallBridgeMessage.DecodeError.malformed) { try CallBridgeMessage.decode(Data(withURL.utf8)) }
        let badID = #"{"v":1,"type":"call","call":"abc-defg-hij/../x","seq":1,"phase":"inCall","at":1800000000000}"#
        #expect(throws: CallBridgeMessage.DecodeError.invalidIdentifier) { try CallBridgeMessage.decode(Data(badID.utf8)) }
        let badPhase = #"{"v":1,"type":"call","call":"aaaaaaaaaaaaaaaa","seq":1,"phase":"muted","at":1800000000000}"#
        #expect(throws: CallBridgeMessage.DecodeError.malformed) { try CallBridgeMessage.decode(Data(badPhase.utf8)) }
        let v2 = #"{"v":2,"type":"call","call":"aaaaaaaaaaaaaaaa","seq":1,"phase":"inCall","at":1800000000000}"#
        #expect(throws: CallBridgeMessage.DecodeError.unsupportedVersion) { try CallBridgeMessage.decode(Data(v2.utf8)) }
        let extraSnapshotKey = #"{"v":1,"type":"heartbeat","ext":"eeeeeeeeeeeeeeee","calls":[{"call":"aaaaaaaaaaaaaaaa","seq":1,"phase":"inCall","title":"x"}],"at":1800000000000}"#
        #expect(throws: CallBridgeMessage.DecodeError.malformed) { try CallBridgeMessage.decode(Data(extraSnapshotKey.utf8)) }
    }

    @Test func acceptsTheExtensionsMessages() throws {
        // Exactly what Support/ChromeExtension/meet-call-bridge/meet-state.js emits.
        let call = #"{"v":1,"type":"call","call":"0123456789abcdef0123456789abcdef","seq":2,"phase":"left","provider":"googleMeet","at":1800000000123}"#
        #expect(try CallBridgeMessage.decode(Data(call.utf8)) == .call(id: "0123456789abcdef0123456789abcdef", seq: 2, phase: .left, provider: .googleMeet, at: 1_800_000_000_123))
        let hb = #"{"v":1,"type":"heartbeat","ext":"eeeeeeeeeeeeeeee","calls":[{"call":"aaaaaaaaaaaaaaaa","seq":1,"phase":"inCall"}],"at":1800000000123}"#
        #expect(try CallBridgeMessage.decode(Data(hb.utf8)) == .heartbeat(extensionInstance: ext, calls: [.init(id: callA, seq: 1, phase: .inCall)], at: 1_800_000_000_123))
        let unstamped = #"{"v":1,"type":"call","call":"aaaaaaaaaaaaaaaa","seq":1,"phase":"left"}"#
        #expect(throws: CallBridgeMessage.DecodeError.malformed) { try CallBridgeMessage.decode(Data(unstamped.utf8)) }
    }

    @Test func framerHandlesSplitAndCoalescedFrames() throws {
        var framer = NativeMessageFramer()
        let a = NativeMessageFramer.frame(Data("{\"a\":1}".utf8))
        let b = NativeMessageFramer.frame(Data("{\"b\":2}".utf8))
        let all = a + b
        #expect(try framer.append(all.prefix(3)).isEmpty)
        let frames = try framer.append(all.dropFirst(3))
        #expect(frames == [Data("{\"a\":1}".utf8), Data("{\"b\":2}".utf8)])
        var big = NativeMessageFramer(maxBytes: 8)
        var thrown: NativeMessageFramer.FrameError?
        do { _ = try big.append(NativeMessageFramer.frame(Data(count: 9))) } catch let error as NativeMessageFramer.FrameError { thrown = error }
        #expect(thrown == .tooLarge(9))
    }

    @Test func hostDropsInvalidMessagesAndDisconnectsOnce() throws {
        var host = CallBridgeNativeHost(bridge: "bridge0000000001")
        let good = CallBridgeMessage.call(id: callA, seq: 1, phase: .inCall, provider: .googleMeet, at: 1_800_000_000_000)
        let input = NativeMessageFramer.frame(Data("{\"v\":1,\"type\":\"nope\"}".utf8)) + NativeMessageFramer.frame(good.encoded())
        let out = try host.consume(input)
        #expect(out == [CallBridgeEnvelope(bridge: "bridge0000000001", hostSeq: 1, body: .message(good))])
        #expect(host.dropped == 1)
        let first = host.finish()
        let second = host.finish()
        let afterFinish = try host.consume(NativeMessageFramer.frame(good.encoded()))
        #expect(first == CallBridgeEnvelope(bridge: "bridge0000000001", hostSeq: 2, body: .disconnected))
        #expect(second == nil)
        #expect(afterFinish.isEmpty)
    }

    @Test func chromeLaunchDetection() {
        #expect(CallBridgeNativeHost.isChromeLaunch(["chrome-extension://\(ChromeNativeHostInstaller.extensionID)/", "--parent-window=0"]))
        #expect(!CallBridgeNativeHost.isChromeLaunch(["mcp"]))
    }

    @Test func installerWritesAPinnedManifestAndDetectsStaleOnes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nmh-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let exe = URL(fileURLWithPath: "/Applications/BellaVox.app/Contents/MacOS/lvtool")
        #expect(ChromeNativeHostInstaller.state(executable: exe, directory: dir) == .notInstalled)
        try ChromeNativeHostInstaller.install(executable: exe, directory: dir)
        #expect(ChromeNativeHostInstaller.state(executable: exe, directory: dir) == .installed)
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: ChromeNativeHostInstaller.manifestURL(in: dir))) as? [String: Any]
        #expect(object?["name"] as? String == "app.bellavox.call_bridge")
        #expect(object?["allowed_origins"] as? [String] == ["chrome-extension://behllphedacfddfoohpckoimehnljfbn/"])
        #expect(ChromeNativeHostInstaller.state(executable: URL(fileURLWithPath: "/tmp/other/lvtool"), directory: dir) == .stale)
        try ChromeNativeHostInstaller.uninstall(directory: dir)
        #expect(ChromeNativeHostInstaller.state(executable: exe, directory: dir) == .notInstalled)
    }

    @Test func extensionManifestKeyMatchesThePinnedExtensionID() throws {
        // The id Chrome assigns = first 32 hex chars of SHA-256(DER public key), mapped 0-f -> a-p.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let manifest = root.appendingPathComponent("Support/ChromeExtension/meet-call-bridge/manifest.json")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any]
        let key = try #require(object?["key"] as? String)
        let der = try #require(Data(base64Encoded: key))
        let id = ExtensionID.fromPublicKey(der)
        #expect(id == ChromeNativeHostInstaller.extensionID)
        let permissions = object?["permissions"] as? [String]
        #expect(Set(permissions ?? []) == ["nativeMessaging", "storage"], "no tabs/history/scripting permissions")
        #expect(object?["host_permissions"] as? [String] == ["https://meet.google.com/*"])
    }
}

/// Chrome's extension id derivation, for the manifest key check.
enum ExtensionID {
    static func fromPublicKey(_ der: Data) -> String {
        let hex = SHA256.hash(data: der).prefix(16).map { String(format: "%02x", $0) }.joined()
        let letters = Array("abcdefghijklmnop")
        return String(hex.map { letters[Int(String($0), radix: 16)!] })
    }
}

@Suite struct CallExitBannerTests {
    @Test func onlyAmbiguousEvidenceIsAReminderAndItSaysUnconfirmed() {
        let reasons: [CallExitBinder.AmbiguousReason] = [.callUIGone, .backInLobby, .bridgeDisconnected, .bridgeSilent, .callNoLongerReported]
        for reason in reasons {
            let banner = CallExitBinder.Status.ambiguous(reason).banner
            #expect(banner?.isReminder == true)
            #expect(banner?.text.hasPrefix("Unconfirmed") == true)
            #expect(banner?.text.contains("Still recording") == true)
        }
        #expect(CallExitBinder.Status.disabled.banner == nil)
        #expect(CallExitBinder.Status.notRecording.banner == nil)
        #expect(CallExitBinder.Status.bound.banner?.isReminder == false)
        #expect(CallExitBinder.Status.conflict.banner?.text.hasPrefix("Manual stop") == true)
        #expect(CallExitBinder.Status.integrationUnavailable.banner?.text.hasPrefix("Manual stop") == true)
    }
}

/// Replays envelopes CAPTURED from a real Chromium + real extension + real lvtool host run
/// against a synthetic Meet-like page (Support/ChromeExtension/tests/chromium-synthetic-meet.e2e.js).
/// Scenarios in order: (1) Leave with the tab still open, (2) tab closed, (3) navigated to
/// another site, (4) controls vanished without Leave, returned, page reloaded, then tab closed.
@Suite struct CapturedChromiumBridgeReplayTests {
    @Test func capturedChromiumSequenceStopsOnlyOnConfirmedExits() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("Fixtures/callbridge/chromium-synthetic-meet.jsonl"), encoding: .utf8)
        let envelopes = text.split(separator: "\n").map { CallBridgeEnvelope.decode(String($0)) }
        #expect(envelopes.allSatisfy { $0 != nil }, "every captured envelope decodes")

        var binder = CallExitBinder()
        binder.setEnabled(true)
        var now = 0.0
        var recordings: [MeetingID] = []
        var stops: [CallExitBinder.Decision] = []
        var statuses: [CallExitBinder.Status] = []
        var lastObserved = 1.0
        func startRecording() {
            let id = MeetingID()
            recordings.append(id)
            // The user starts the next recording right after the previous stop.
            binder.recordingStarted(id, at: lastObserved)
        }
        startRecording()
        for envelope in envelopes.compactMap({ $0 }) {
            now += 1
            if case .message(let message) = envelope.body {
                switch message {
                case .call(_, _, _, _, let at), .heartbeat(_, _, let at): lastObserved = at
                }
            }
            let decisions = binder.receive(envelope, at: now)
            statuses.append(binder.status)
            if !decisions.isEmpty {
                stops += decisions
                binder.recordingEnded() // AppModel's stop path
                startRecording() // the user starts the next scenario's recording
            }
        }
        #expect(stops == [
            .stop(recordings[0], .leftCall),
            .stop(recordings[1], .tabClosed),
            .stop(recordings[2], .navigatedAway),
            .stop(recordings[3], .tabClosed),
        ])
        // Scenario 4's non-exits were visible as unconfirmed reminders, never stops.
        #expect(statuses.contains(.ambiguous(.callUIGone)))
        #expect(statuses.contains(.ambiguous(.backInLobby)))
    }
}

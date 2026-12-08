import Foundation
import LVCore
import Synchronization
import Testing
@testable import LVCapture

private let zoom = MicrophoneProcess(pid: 100, bundleID: "us.zoom.xos")
private let teams = MicrophoneProcess(pid: 101, bundleID: "com.microsoft.teams2")
private let chrome = MicrophoneProcess(pid: 200, bundleID: "com.google.Chrome")
private func chrome(_ url: String) -> MicrophoneProcess {
    MicrophoneProcess(pid: 200, bundleID: "com.google.Chrome.helper", browserURL: URL(string: url))
}

/// Runs a scripted timeline: `(time, processes)` pairs, collecting events with their times.
private func run(_ detector: inout CallDetector, _ steps: [(Double, [MicrophoneProcess])]) -> [(Double, CallDetectorEvent)] {
    var out: [(Double, CallDetectorEvent)] = []
    for (time, processes) in steps {
        for event in detector.observe(processes, at: time) { out.append((time, event)) }
    }
    return out
}

/// Samples every `step` seconds from `from` to `to` inclusive with the same processes.
private func hold(_ processes: [MicrophoneProcess], from: Double, to: Double, step: Double = 0.5) -> [(Double, [MicrophoneProcess])] {
    stride(from: from, through: to, by: step).map { ($0, processes) }
}

private func detected(_ events: [(Double, CallDetectorEvent)]) -> [(Double, CallDetection)] {
    events.compactMap { if case .callDetected(let d) = $0.1 { return ($0.0, d) }; return nil }
}

private func ended(_ events: [(Double, CallDetectorEvent)]) -> [(Double, CallDetection, Double)] {
    events.compactMap { if case .callEnded(let d, let last) = $0.1 { return ($0.0, d, last) }; return nil }
}

@Suite struct CallDetectorTests {
    @Test func knownAppDetectedAfterTwoSeconds() {
        var detector = CallDetector()
        let events = run(&detector, hold([zoom], from: 0, to: 3))
        let hits = detected(events)
        #expect(hits.count == 1)
        #expect(hits.first?.0 == 2.0)
        #expect(hits.first?.1 == CallDetection(appID: "us.zoom.xos", provider: .zoom, kind: .knownApp, startedAt: 0, detectedAt: 2))
        #expect(detector.activeCalls.map(\.appID) == ["us.zoom.xos"])
    }

    @Test func genericBrowserNeedsTwentySeconds() {
        var detector = CallDetector()
        let events = run(&detector, hold([chrome], from: 0, to: 25))
        let hits = detected(events)
        #expect(hits.count == 1)
        #expect(hits.first?.0 == 20.0)
        #expect(hits.first?.1.kind == .genericBrowser)
        #expect(hits.first?.1.provider == nil)
        #expect(hits.first?.1.appID == "com.google.chrome")
    }

    @Test func browserOnKnownCallSiteUsesShortWindow() {
        var detector = CallDetector()
        let events = run(&detector, hold([chrome("https://meet.google.com/abc-defg-hij")], from: 0, to: 3))
        let hits = detected(events)
        #expect(hits.map(\.0) == [2.0])
        #expect(hits.first?.1.provider == .googleMeet)
        #expect(hits.first?.1.kind == .knownSite)
    }

    @Test func browserUpgradedToCallSiteMidAccumulation() {
        var detector = CallDetector()
        var steps = hold([chrome], from: 0, to: 5)
        steps += hold([chrome("https://teams.microsoft.com/l/meetup-join/xyz")], from: 5.5, to: 6)
        let hits = detected(run(&detector, steps))
        // Stability is measured from first mic use (0 s), so the upgrade triggers immediately.
        #expect(hits.map(\.0) == [5.5])
        #expect(hits.first?.1.provider == .microsoftTeams)
        #expect(hits.first?.1.startedAt == 0)
    }

    @Test func meetLandingPageIsGeneric() {
        var detector = CallDetector()
        let hits = detected(run(&detector, hold([chrome("https://meet.google.com/landing")], from: 0, to: 10)))
        #expect(hits.isEmpty)
    }

    @Test func briefDropoutWithinGraceKeepsStabilityTimer() {
        var detector = CallDetector()
        var steps = hold([zoom], from: 0, to: 1)
        steps += [(1.5, []), (2.5, [])] // absent 1.5 s since last seen at 1.0
        steps += hold([zoom], from: 3, to: 3)
        let hits = detected(run(&detector, steps))
        #expect(hits.map(\.0) == [3.0])
        #expect(hits.first?.1.startedAt == 0)
    }

    @Test func dropoutBeyondGraceResetsStabilityTimer() {
        var detector = CallDetector()
        var steps = hold([zoom], from: 0, to: 1)
        steps += [(2, []), (3.5, [])] // 2.5 s since last seen > 2.0 grace
        steps += hold([zoom], from: 4, to: 7)
        let hits = detected(run(&detector, steps))
        #expect(hits.map(\.0) == [6.0])
        #expect(hits.first?.1.startedAt == 4)
    }

    @Test func sparseSamplingIsNotAnObservedDropout() {
        var detector = CallDetector()
        // Held at 0 and again at 5: no absent observation in between, so no reset.
        let hits = detected(run(&detector, [(0, [zoom]), (5, [zoom])]))
        #expect(hits.map(\.0) == [5.0])
        #expect(hits.first?.1.startedAt == 0)
    }

    @Test func callEndedAfterThreeSecondsOffMic() {
        var detector = CallDetector()
        var steps = hold([zoom], from: 0, to: 10)
        steps += hold([], from: 11, to: 15)
        let events = run(&detector, steps)
        let ends = ended(events)
        #expect(ends.count == 1)
        #expect(ends.first?.0 == 13.0) // last held at 10.0
        #expect(ends.first?.2 == 10.0)
        #expect(ends.first?.1.appID == "us.zoom.xos")
        #expect(detector.activeCalls.isEmpty)
    }

    @Test func playbackAndFailedReadsKeepAnAlreadyObservedCallPresent() {
        var detector = CallDetector()
        let mic = [MicrophoneProcess(pid: 1, bundleID: "us.zoom.xos")]
        #expect(detector.observe([], at: 0, playback: ["us.zoom.xos"]).isEmpty)
        _ = detector.observe(mic, at: 1)
        let started = detector.observe(mic, at: 3)
        guard case .callDetected(let call)? = started.first else {
            Issue.record("Expected a call after observing the microphone.")
            return
        }
        #expect(detector.observe([], at: 6, playback: [call.appID]).isEmpty)
        #expect(detector.observe([], at: 10, inputAvailable: false).isEmpty)
        #expect(detector.observe([], at: 12).isEmpty)
        #expect(detector.observe([], at: 13) == [.callEnded(call, lastHeldAt: 3)])
    }

    @Test func lockedBrowserPlaybackDoesNotKeepTheCallPresent() {
        var detector = CallDetector()
        let mic = [MicrophoneProcess(pid: 1, bundleID: "com.google.Chrome",
                                     browserURL: URL(string: "https://meet.google.com/abc-defg-hij"))]
        _ = detector.observe(mic, at: 0)
        #expect(detector.observe(mic, at: 2).count == 1)
        #expect(detector.observe([], at: 5, playback: ["com.google.chrome"]).isEmpty)
        #expect(detector.observe([], at: 8, playback: ["com.google.chrome"], sessionLocked: true).count == 1)
    }

    @Test func shortDropDuringActiveCallDoesNotEndIt() {
        var detector = CallDetector()
        var steps = hold([zoom], from: 0, to: 5)
        steps += [(6, []), (7.5, [])] // 2.5 s off mic < 3 s
        steps += hold([zoom], from: 8, to: 12)
        steps += hold([], from: 12.5, to: 16)
        let events = run(&detector, steps)
        #expect(detected(events).count == 1)
        #expect(ended(events).map(\.0) == [15.0])
    }

    @Test func snoozedCallStaysSuppressedUntilSixtySecondsOffMic() {
        var detector = CallDetector()
        _ = run(&detector, hold([zoom], from: 0, to: 3))
        detector.snooze(appID: "US.ZOOM.XOS")
        #expect(detector.isSnoozed(appID: "us.zoom.xos"))
        #expect(detector.activeCalls.isEmpty)

        // Keeps holding the mic: no new detection, and no callEnded after leaving.
        var events = run(&detector, hold([zoom], from: 4, to: 30, step: 1))
        events += run(&detector, hold([], from: 31, to: 60, step: 1))
        // Back within 60 s of last use (30): still suppressed.
        events += run(&detector, hold([zoom], from: 61, to: 70, step: 1))
        #expect(events.isEmpty)
        #expect(detector.isSnoozed(appID: "us.zoom.xos"))

        // Off mic for a full 60 s: suppression clears, then a fresh call is detected.
        events += run(&detector, hold([], from: 71, to: 131, step: 1))
        #expect(!detector.isSnoozed(appID: "us.zoom.xos"))
        events += run(&detector, hold([zoom], from: 132, to: 135, step: 1))
        #expect(detected(events).map(\.0) == [134.0])
    }

    @Test func snoozeOneAppDoesNotAffectAnother() {
        var detector = CallDetector()
        detector.snooze(appID: "us.zoom.xos")
        let hits = detected(run(&detector, hold([zoom, teams], from: 0, to: 3)))
        #expect(hits.map(\.1.appID) == ["com.microsoft.teams2"])
    }

    @Test func observationGapResetsAccumulation() {
        var detector = CallDetector()
        // 19 s of generic browser use, then a 30 s gap (sleep), then 5 more seconds.
        var steps = hold([chrome], from: 0, to: 19)
        steps += hold([chrome], from: 49, to: 54)
        #expect(detected(run(&detector, steps)).isEmpty)
        // Accumulation restarted at 49: detection at 69.
        let hits = detected(run(&detector, hold([chrome], from: 54.5, to: 70)))
        #expect(hits.map(\.0) == [69.0])
    }

    @Test func observationGapDoesNotEndActiveCall() {
        var detector = CallDetector()
        var steps = hold([zoom], from: 0, to: 5)
        steps += [(60, [])] // woke from sleep; app not on mic yet
        steps += hold([zoom], from: 61, to: 62)
        let events = run(&detector, steps)
        #expect(ended(events).isEmpty)
        #expect(detector.activeCalls.count == 1)
        // After the stall, absence is measured from the wake observation.
        let later = run(&detector, hold([], from: 63, to: 66))
        #expect(ended(later).map(\.0) == [65.0])
    }

    @Test func timeGoingBackwardsIsTreatedAsStall() {
        var detector = CallDetector()
        _ = run(&detector, hold([chrome], from: 100, to: 115))
        let hits = detected(run(&detector, hold([chrome], from: 0, to: 10)))
        #expect(hits.isEmpty)
    }

    @Test func unknownAndExcludedAppsAreIgnored() {
        var detector = CallDetector()
        let others = [
            MicrophoneProcess(pid: 1, bundleID: "com.apple.VoiceMemos"),
            MicrophoneProcess(pid: 2, bundleID: "app.localvoice.LocalVoice"),
            MicrophoneProcess(pid: 3, bundleID: nil),
            MicrophoneProcess(pid: 4, bundleID: ""),
        ]
        #expect(run(&detector, hold(others, from: 0, to: 30)).isEmpty)
        #expect(detector.candidates.isEmpty)
    }

    @Test func helperProcessesFoldOntoParentAndBestKindWins() {
        var detector = CallDetector()
        let processes = [
            MicrophoneProcess(pid: 1, bundleID: "com.google.Chrome.helper"),
            MicrophoneProcess(pid: 2, bundleID: "com.google.Chrome.helper.renderer", browserURL: URL(string: "https://app.zoom.us/wc/123/join")),
        ]
        let hits = detected(run(&detector, hold(processes, from: 0, to: 2)))
        #expect(hits.count == 1)
        #expect(hits.first?.1.appID == "com.google.chrome")
        #expect(hits.first?.1.provider == .zoom)
    }

    @Test func eventsAreDeterministicAcrossMultipleApps() {
        var a = CallDetector()
        var b = CallDetector()
        let steps = hold([teams, zoom], from: 0, to: 3)
        let ea = run(&a, steps).map(\.1)
        let eb = run(&b, steps.map { ($0.0, $0.1.reversed()) }).map(\.1)
        #expect(ea == eb)
        #expect(detected(run(&a, [])).isEmpty)
        #expect(a.activeCalls.map(\.appID) == ["com.microsoft.teams2", "us.zoom.xos"])
    }

    @Test func resetClearsState() {
        var detector = CallDetector()
        _ = run(&detector, hold([zoom], from: 0, to: 3))
        detector.reset()
        #expect(detector.activeCalls.isEmpty)
        #expect(detector.lastObservation == nil)
    }
}

@Suite struct CallAppCatalogTests {
    @Test func knownAppsMatchCaseInsensitivelyWithHelpers() {
        #expect(CallAppCatalog.match(bundleID: "us.zoom.xos") == .app(id: "us.zoom.xos", provider: .zoom))
        #expect(CallAppCatalog.match(bundleID: "com.microsoft.teams2.helper") == .app(id: "com.microsoft.teams2", provider: .microsoftTeams))
        #expect(CallAppCatalog.match(bundleID: "com.tinyspeck.slackmacgap") == .app(id: "com.tinyspeck.slackmacgap", provider: .slack))
        #expect(CallAppCatalog.match(bundleID: "com.apple.FaceTime") == .app(id: "com.apple.facetime", provider: .faceTime))
        #expect(CallAppCatalog.match(bundleID: "com.hnc.Discord") == .app(id: "com.hnc.discord", provider: .discord))
        #expect(CallAppCatalog.match(bundleID: "Cisco-Systems.Spark") == .app(id: "cisco-systems.spark", provider: .webex))
        #expect(CallAppCatalog.match(bundleID: "net.whatsapp.WhatsApp") == .app(id: "net.whatsapp.whatsapp", provider: .whatsApp))
        #expect(CallAppCatalog.match(bundleID: "app.tuple.app") == .app(id: "app.tuple.app", provider: .tuple))
        #expect(CallAppCatalog.match(bundleID: "co.teamport.around") == .app(id: "co.teamport.around", provider: .around))
    }

    @Test func prefixMatchingRequiresDotBoundary() {
        // "com.microsoft.teams" must not swallow an unrelated "com.microsoft.teamsx".
        #expect(CallAppCatalog.match(bundleID: "com.microsoft.teamsx") == nil)
        #expect(CallAppCatalog.match(bundleID: "com.microsoft.teams") == .app(id: "com.microsoft.teams", provider: .microsoftTeams))
    }

    @Test func browsersIncludingChannelsAndWebKit() {
        #expect(CallAppCatalog.match(bundleID: "com.apple.Safari") == .browser(id: "com.apple.safari"))
        #expect(CallAppCatalog.match(bundleID: "com.apple.WebKit.GPU") == .browser(id: "com.apple.webkit.gpu"))
        #expect(CallAppCatalog.match(bundleID: "com.google.Chrome.canary") == .browser(id: "com.google.chrome"))
        #expect(CallAppCatalog.match(bundleID: "company.thebrowser.Browser") == .browser(id: "company.thebrowser.browser"))
        #expect(CallAppCatalog.match(bundleID: "org.mozilla.firefox") == .browser(id: "org.mozilla.firefox"))
        #expect(CallAppCatalog.match(bundleID: "com.apple.TextEdit") == nil)
    }
}

@Suite struct CallLinkParserTests {
    private func provider(_ s: String) -> CallProvider? { URL(string: s).flatMap(CallLinkParser.provider(for:)) }

    @Test func browserAndJoinURLs() {
        #expect(provider("https://meet.google.com/abc-defg-hij") == .googleMeet)
        #expect(provider("https://meet.google.com/abc-defg-hij?authuser=1") == .googleMeet)
        #expect(provider("https://meet.google.com/") == nil)
        #expect(provider("https://meet.google.com/ABC-DEFG-HIJ") == .googleMeet) // path is lowercased first
        #expect(provider("https://meet.google.com/ab-defg-hij") == nil)
        #expect(provider("https://us02web.zoom.us/j/81234567890?pwd=abc") == .zoom)
        #expect(provider("https://app.zoom.us/wc/81234567890/join") == .zoom)
        #expect(provider("https://zoom.us/pricing") == nil)
        #expect(provider("https://teams.microsoft.com/l/meetup-join/19%3ameeting") == .microsoftTeams)
        #expect(provider("https://teams.live.com/meet/9876") == .microsoftTeams)
        #expect(provider("https://acme.webex.com/meet/jdoe") == .webex)
        #expect(provider("https://web.whatsapp.com/") == .whatsApp)
        #expect(provider("https://discord.com/channels/1/2") == .discord)
        #expect(provider("https://discord.com/nitro") == nil)
        #expect(provider("https://app.slack.com/huddle/T1/C1") == .slack)
        #expect(provider("https://facetime.apple.com/join#v=1&p=abc") == .faceTime)
        #expect(provider("https://meet.jit.si/MyRoom") == .jitsi)
        #expect(provider("https://example.com/abc-defg-hij") == nil)
        #expect(provider("ftp://zoom.us/j/1") == nil)
        #expect(provider("zoommtg://zoom.us/join?confno=1") == .zoom)
    }

    @Test func firstCallLinkInFreeText() {
        let notes = """
        Agenda: <b>roadmap</b>. Docs at https://example.com/doc.
        Join Zoom Meeting
        https://acme.zoom.us/j/81234567890?pwd=xyz.
        Or Meet: https://meet.google.com/abc-defg-hij
        """
        let link = CallLinkParser.firstCallLink(in: notes)
        #expect(link?.provider == .zoom)
        #expect(link?.url.absoluteString == "https://acme.zoom.us/j/81234567890?pwd=xyz")
        #expect(CallLinkParser.firstCallLink(in: "Room 4B, no link") == nil)
        #expect(CallLinkParser.firstCallLink(in: "(HTTPS://MEET.GOOGLE.COM/abc-defg-hij)")?.provider == .googleMeet)
        #expect(CallLinkParser.firstCallLink(in: "Ünïcödé prefix https://teams.live.com/meet/1 🎉")?.provider == .microsoftTeams)
    }

    @Test func meetCodeShape() {
        #expect(CallLinkParser.isMeetCode("/abc-defg-hij"))
        #expect(CallLinkParser.isMeetCode("/abc-defg-hij/"))
        #expect(!CallLinkParser.isMeetCode("/abc-defg-hi1"))
        #expect(!CallLinkParser.isMeetCode("/lookup/abc"))
    }
}

// MARK: - Monitor (fake probe)

final class FakeProbe: ActiveMicrophoneProbing {
    private let current = Mutex<[MicrophoneProcess]>([])
    func set(_ processes: [MicrophoneProcess]) { current.withLock { $0 = processes } }
    func activeInputProcesses() -> [MicrophoneProcess] { current.withLock { $0 } }
}

struct FixedBrowserURL: BrowserURLProviding {
    let url: URL?
    func activeURL(bundleID: String, pid: Int32) async -> URL? { url }
}

@Suite struct MicrophoneActivityMonitorTests {
    @Test func unnamedHelperResolvesToChromeButNotToATab() async throws {
        let parents: [Int32: Int32] = [23: 22, 22: 21]
        let owner = try #require(ActiveMicrophoneProbe.callOwner(
            of: 23, applicationID: { $0 == 21 ? "com.google.Chrome.beta" : nil }, parentPID: { parents[$0] }
        ))
        let probe = FakeProbe()
        let monitor = MicrophoneActivityMonitor(probe: probe)
        probe.set([MicrophoneProcess(pid: 23, bundleID: owner)])
        #expect(await monitor.poll(at: 0).isEmpty)
        #expect(await monitor.poll(at: 10).isEmpty)
        let events = await monitor.poll(at: 20)
        let expected = CallDetection(appID: "com.google.chrome", provider: nil, kind: .genericBrowser, startedAt: 0, detectedAt: 20)
        #expect(events == [.callDetected(expected)])
    }

    @Test func missingProcessMetadataAndUnrelatedAppsDoNotImplyChrome() {
        let parents: [Int32: Int32] = [23: 22, 22: 21]
        #expect(ActiveMicrophoneProbe.callOwner(of: 23, applicationID: { _ in nil }, parentPID: { _ in nil }) == nil)
        #expect(ActiveMicrophoneProbe.callOwner(of: 23, applicationID: { _ in nil }, parentPID: { $0 }) == nil)
        let apps: [Int32: String] = [22: "com.example.unrelated", 21: "com.google.Chrome"]
        #expect(ActiveMicrophoneProbe.callOwner(of: 23, applicationID: { apps[$0] }, parentPID: { parents[$0] }) == nil)
    }

    @Test func pollsProbeAndPublishesEvents() async {
        let probe = FakeProbe()
        let monitor = MicrophoneActivityMonitor(probe: probe, browserURLs: FixedBrowserURL(url: URL(string: "https://meet.google.com/abc-defg-hij")))
        let stream = await monitor.events()
        probe.set([MicrophoneProcess(pid: 9, bundleID: "com.google.Chrome")])
        #expect(await monitor.poll(at: 0).isEmpty)
        let events = await monitor.poll(at: 2)
        #expect(events.count == 1)
        guard case .callDetected(let detection) = events.first else {
            Issue.record("expected detection")
            return
        }
        #expect(detection.provider == .googleMeet)
        #expect(detection.kind == .knownSite)

        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() == events.first)

        await monitor.snooze(appID: detection.appID)
        #expect(await monitor.activeCalls.isEmpty)
        probe.set([])
        #expect(await monitor.poll(at: 10).isEmpty) // snoozed: no callEnded
    }

    @Test func realProbeDoesNotCrash() {
        // HAL metadata only; the result depends on the machine, so only sanity-check it.
        let processes = ActiveMicrophoneProbe().activeInputProcesses()
        #expect(processes.allSatisfy { $0.pid != getpid() })
    }
}

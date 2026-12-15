import CryptoKit
import Foundation
import LVCore
import LVInference
import LVMeetings
import LVModelAssets
import LVStorage
import LVTestSupport
import Testing

struct SpeakerphoneReplayTests {
    private func clip(_ name: String, _ digest: String) throws -> [Float] {
        let url = ReproEnvironment.manifestURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/echo/\(name).wav")
        let pcm = try Data(contentsOf: url).dropFirst(4096)
        let hash = SHA256.hash(data: pcm).map { String(format: "%02x", $0) }.joined()
        try #require(hash == digest)
        return pcm.withUnsafeBytes { $0.bindMemory(to: Int16.self).map { Float($0) / 32768 } }
    }

    @Test(.enabled(if: ReproEnvironment.env["LV_BOUNDARY_REPLAY"] == "1"), .timeLimit(.minutes(10)))
    func boundaryReplay() async throws {
        let local = try clip("local", "124e06bce068937a073c87bf6ea77d3d8ce513bcb1837759e157e4ae153719b3")
        let manifest = try ModelAssetStore.loadManifest(from: ReproEnvironment.manifestURL)
        let models = try #require(ReproEnvironment.env["LV_MODELS_DIR"])
        let assets = ModelAssetStore(manifest: manifest, searchRoots: [URL(fileURLWithPath: models)], allowCandidate: true)
        let engine = InferenceScheduler(factory: ReproEngineFactory(assets: assets))
        defer { Task { await engine.shutdown() } }
        let diarizer = ModelDescriptor(kind: .diarizer, assetSetId: manifest.assetSetId, componentId: "diarizer", revision: "replay")
        var suppression = EchoSuppression()
        suppression.parameters.reconcileTranscriptEcho = true
        suppression.parameters.reduceReference = ReproEnvironment.env["LV_REFERENCE_REDUCTION"] == "1"
        let garden = try clip("garden", "874cacdaca6f2eea142f0796cbae863cf68fa40661503483607994fe21be7903")
        let map = try clip("map", "03b7f7cc24440c533b4cef3bb7057b107aaee38a2021f133a6d8ce7e7eaa2d71")
        let lights = try clip("lights", "d7f2112b58adff38b57b84335ade782b02b5231eeb79351ab4b2867838becb26")
        let sure = try clip("sure", "313a9daa6528ffea3217217d2e6f1ab7fb6c1185d0c53cd85052acffe8d640fd")
        let agreed = try clip("agreed", "03bf8abaf3893d226b058dfd6f7a33fea9799fea592ad8a96429cfe1b3aa7e42")
        let shortLocal = try clip("shortLocal", "b07f90da63dc5480656089eb57955c2ebd7f9ea762ea78335ca12c1ec763a5de")
        let agreedLocal = try clip("agreedLocal", "819c259b2e6108fb45f06180a1d0198c536213341715256a681591a4bfcfe213")

        var system = [Float](repeating: 0, count: 77 * 16000)
        var mic = system
        func mix(_ clip: [Float], into track: inout [Float], at seconds: Double, gain: Float) {
            let start = Int((seconds * 16000).rounded())
            for i in clip.indices { track[start + i] += gain * clip[i] }
        }
        // Sentence starts, not acoustic delays. A quiet independent speaker and deliberate
        // same-text replies occupy separate negative-control windows.
        let events: [(Double, [Float])] = [
            (14, garden), (17.15, map), (20.35, lights), (24, garden),
            (48, map), (51.1, sure), (52.1, agreed), (53.1, lights),
            (66, garden), (71, map)
        ]
        for (start, clip) in events {
            mix(clip, into: &system, at: start, gain: 1)
            mix(clip, into: &mic, at: start + 0.08, gain: 0.76)
            mix(clip, into: &mic, at: start + 0.12, gain: 0.035)
        }
        mix(local, into: &mic, at: 31, gain: 0.12)
        mix(local, into: &mic, at: 38, gain: 0.7)
        mix(shortLocal, into: &mic, at: 57, gain: 0.55)
        mix(agreedLocal, into: &mic, at: 59, gain: 0.55)
        func check(_ path: String, _ segments: [TranscriptSegment]) {
            func labels(_ source: CaptureSourceID) -> [String] {
                segments.filter { $0.source == source }.flatMap(\.words).map { $0.text.lowercased().filter(\.isLetter) }
            }
            let micWords = labels(.microphone)
            let systemWords = labels(.systemAudio)
            let markers = ["garden", "map", "lanterns", "course", "agreed", "purple"]
            let m = markers.map { token in micWords.count { $0 == token } }
            let r = markers.map { token in systemWords.count { $0 == token } }
            print("BOUNDARY \(path) mic=\(m) system=\(r)")
            // Total counts alone could hide a dropped local repeat plus a leaked copy.
            let micRows = segments.filter { $0.source == .microphone }
            #expect(micRows.count == 4)
            for (time, term) in [(31.0, "purple"), (38, "purple"), (57, "course"), (59, "agreed")] {
                #expect(micRows.contains { abs($0.start - time) < 0.6 && $0.text.lowercased().contains(term) })
            }
            #expect(r == [3, 3, 2, 1, 1, 0])
            #expect(m == [0, 0, 0, 1, 1, 2])
        }
        for live in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = FileMeetingStore(paths: AppPaths(root: root))
            let origin = HostTime(nanos: 50_000_000_000)
            let scheduler = ObservingScheduler(inner: engine, origin: origin, tracks: [.microphone: mic, .systemAudio: system])
            let capture = PacedCapture(microphone: mic, system: system, origin: origin, speed: 24)
            let session = MeetingSession(store: store, capture: capture, clock: ManualClock(start: origin))
            let id = try await session.start(title: "Synthetic", sources: [.microphone, .systemAudio])
            let rolling = RollingTranscriber(store: store, scheduler: scheduler, configuration: .init(echoSuppression: suppression))
            if live { await rolling.start(meetingID: id, origin: origin, sources: [.microphone, .systemAudio]) }
            while await !capture.finishedFeeding { try await Task.sleep(for: .milliseconds(20)) }
            if live {
                // Observe the same published snapshot the app uses, before closing the tracks.
                let deadline = ContinuousClock.now + .seconds(20)
                while (await rolling.latestTranscript?.coveredSeconds ?? 0) < 60, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(100))
                }
                let preview = try #require(await rolling.latestTranscript)
                #expect(preview.coveredSeconds >= 60)
                let firstMinute = preview.segments.filter { $0.source == .microphone && $0.start < 60 }
                print("BOUNDARY preview micRows=\(firstMinute.count) coverage=\(preview.coveredSeconds)")
                #expect(firstMinute.count == 4)
                #expect(firstMinute.allSatisfy { (30...41).contains($0.start) || (56.7...59.5).contains($0.start) })
            }
            let summary = try await session.stop()
            #expect(summary.issues.isEmpty)
            if live {
                _ = await rolling.stop()
                let draft = try #require(try await store.loadRolling(id))
                #expect(!draft.isIncomplete && draft.errorMessage == nil)
                check("draft", draft.segments)
            }
            await scheduler.beginFinalize()
            let final = try await MeetingFinalizer(scheduler: scheduler, store: store, diarizerModel: diarizer,
                                                   echoSuppression: suppression).finalize(id)
            #expect(final.diarizerModel == diarizer)
            check(live ? "afterLive" : "offline", final.segments)
            if live {
                let again = try await MeetingFinalizer(scheduler: scheduler, store: store, diarizerModel: diarizer,
                                                       echoSuppression: suppression).finalize(id)
                check("reprocess", again.segments)
            }
        }
    }

    @Test(.enabled(if: ReproEnvironment.env["LV_ECHO_REPLAY"] == "1"), .timeLimit(.minutes(10)))
    func pairedSpeech() async throws {
        let remote = try clip("remote", "c529f85a91d9dd947051784c6d04948b73552b067027e3a61875d0d4b4b5a068")
        let local = try clip("local", "124e06bce068937a073c87bf6ea77d3d8ce513bcb1837759e157e4ae153719b3")
        let reply = try clip("reply", "496ff77abb9c4e4e7d4f278f0ee83121e10ed689a277b0c8834dc9ac7bc413c0")
        let manifest = try ModelAssetStore.loadManifest(from: ReproEnvironment.manifestURL)
        let models = try #require(ReproEnvironment.env["LV_MODELS_DIR"])
        let assets = ModelAssetStore(manifest: manifest, searchRoots: [URL(fileURLWithPath: models)], allowCandidate: true)
        let engine = InferenceScheduler(factory: ReproEngineFactory(assets: assets))
        defer { Task { await engine.shutdown() } }
        let diarizer = ModelDescriptor(kind: .diarizer, assetSetId: manifest.assetSetId, componentId: "diarizer", revision: "replay")
        let other = try clip("other", "af7283243c308520c235f3cd541f98d1a827f339ef2de05301391c61afb90716")
        var suppression: EchoSuppression = ReproEnvironment.env["LV_ECHO_RAW"] == "1" ? .disabled : EchoSuppression()
        suppression.parameters.suppressPostMuteCopies = ReproEnvironment.env["LV_ECHO_EXPERIMENT"] == "1"
        suppression.parameters.reconcileTranscriptEcho = ReproEnvironment.env["LV_ECHO_PARITY"] == "1"
        suppression.parameters.reduceReference = ReproEnvironment.env["LV_REFERENCE_REDUCTION"] == "1"
        let cases = ["mic", "far", "headphones", "bleed", "double", "quiet", "reply", "lead", "late", "mute", "gap",
                     "muteReply", "muteQuiet", "muteDouble", "clearReply", "muteClearReply", "soft", "muteSoft",
                     "repeat", "muteOther", "muteLead", "muteLate", "muteRepeat", "muteAfter",
                     "mutePrefix", "muteSuffix", "muteMiddle"]
        let probes = ["probeQuiet", "probeShort", "probeDrift", "probeRoom"]
        for name in ReproEnvironment.env["LV_REFERENCE_PROBES"] == "1" ? probes : cases {
            let muted = name.hasPrefix("mute") || name == "gap"
            let start = muted ? 21 : 1
            var system = [Float](repeating: 0, count: (start + 5) * 16000)
            var mic = system
            func mix(_ samples: [Float], into track: inout [Float], at base: Int, gain: Float) {
                for index in samples.indices { track[base + index] += samples[index] * gain }
            }
            if muted {
                for second in stride(from: 1, through: 17, by: 4) {
                    mix(remote, into: &system, at: second * 16000, gain: 1)
                }
            }
            let base = start * 16000
            let phrase = name == "muteOther" || probes.contains(name) ? other : remote
            if name != "mic" { mix(phrase, into: &system, at: base, gain: 1) }
            if probes.contains(name) {
                // Different text, fractional-frame delay, gains and reflection time.
                let origin = base + 2731
                for i in phrase.indices {
                    let drift = name == "probeDrift" ? i / 4000 : 0
                    mic[origin + i + drift] += phrase[i] * 0.23
                    mic[origin + i + drift + 393] += phrase[i] * 0.046
                    if name == "probeRoom" { mic[origin + i + 1313] += phrase[i] * 0.021 }
                }
                if name == "probeShort" { mix(reply, into: &mic, at: base + 23340, gain: 0.5) }
                else { mix(local, into: &mic, at: base + 12345, gain: name == "probeQuiet" ? 0.12 : 0.7) }
            } else if !["mic", "headphones", "far"].contains(name) {
                let delay = name.lowercased().hasSuffix("lead") ? -6400 : name.lowercased().hasSuffix("late") ? 16000 : 960
                mix(phrase, into: &mic, at: base + delay, gain: name == "muteOther" ? 0.28 : 0.18)
                mix(phrase, into: &mic, at: base + delay + 640, gain: 0.035)
            }
            if name == "gap" { mic.replaceSubrange((base + 16000)..<(base + 22400), with: repeatElement(0, count: 6400)) }
            if name == "mutePrefix" || name == "muteMiddle" {
                for index in (base + 35200)..<mic.count { mic[index] = 0 }
            }
            if name == "muteSuffix" || name == "muteMiddle" {
                for index in base..<(base + 12800) { mic[index] = 0 }
            }
            if ["mic", "headphones", "double", "quiet", "muteQuiet", "muteDouble", "soft", "muteSoft"].contains(name) {
                let gain: Float = name.lowercased().contains("quiet") ? 0.09 : name.lowercased().contains("soft") ? 0.24 : 0.8
                mix(local, into: &mic, at: base + 3200, gain: gain)
            }
            if name == "reply" || name == "muteReply" { mix(reply, into: &mic, at: base + 16000, gain: 0.45) }
            if name == "clearReply" || name == "muteClearReply" { mix(reply, into: &mic, at: base + 44800, gain: 0.8) }
            if name == "repeat" || name == "muteRepeat" { mix(remote, into: &mic, at: base + 11200, gain: 0.8) }
            if name == "muteAfter" { mix(reply, into: &mic, at: base + 60800, gain: 0.8) }
            for live in [true, false] {
                let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: root) }
                let store = FileMeetingStore(paths: AppPaths(root: root))
                let origin = HostTime(nanos: 50_000_000_000)
                let scheduler = ObservingScheduler(inner: engine, origin: origin, tracks: [.microphone: mic, .systemAudio: system])
                let capture = PacedCapture(microphone: mic, system: system, origin: origin, speed: 24)
                let session = MeetingSession(store: store, capture: capture, clock: ManualClock(start: origin))
                let id = try await session.start(title: "Synthetic", sources: [.microphone, .systemAudio])
                let rolling = RollingTranscriber(store: store, scheduler: scheduler, configuration: .init(echoSuppression: suppression))
                if live { await rolling.start(meetingID: id, origin: origin, sources: [.microphone, .systemAudio]) }
                while await !capture.finishedFeeding { try await Task.sleep(for: .milliseconds(20)) }
                let summary = try await session.stop()
                #expect(summary.issues.isEmpty)
                if live {
                    _ = await rolling.stop()
                    let draft = try #require(try await store.loadRolling(id))
                    #expect(!draft.isIncomplete && draft.errorMessage == nil)
                    report(name, "draft", draft.segments)
                }
                await scheduler.beginFinalize()
                let final = try await MeetingFinalizer(scheduler: scheduler, store: store, diarizerModel: diarizer,
                                                       echoSuppression: suppression).finalize(id)
                #expect(final.diarizerModel == diarizer)
                let calls = await scheduler.finalizeCalls
                let reconciles = suppression.enabled && suppression.parameters.reconcileTranscriptEcho
                let skipsASR = live && (!reconciles || name == "far")
                if !suppression.parameters.reduceReference { #expect((calls == 0) == skipsASR) }
                let path = live ? (reconciles ? "afterLive" : "reuse") : "offline"
                report(name, path, final.segments)
            }
        }
    }

    private func report(_ name: String, _ path: String, _ segments: [TranscriptSegment]) {
        let mic = segments.filter { $0.source == .microphone }.map(\.text).joined(separator: " ").lowercased()
        let system = segments.filter { $0.source == .systemAudio }.map(\.text).joined(separator: " ").lowercased()
        let markers = name == "muteOther" || name.hasPrefix("probe") ? ["yellow", "flowers", "kitchen", "window"] : ["silver", "train", "station", "sunset"]
        func counts(_ text: String) -> [Int] { markers.map { text.components(separatedBy: $0).count - 1 } }
        let local = ["purple", "folder", "office", "tomorrow", "yes"].filter { mic.contains($0) }
        let hasLeadIn = name.hasPrefix("mute") || name == "gap"
        let expected = name == "mic" ? 0 : (hasLeadIn && name != "muteOther" ? 6 : 1)
        #expect(counts(system) == Array(repeating: expected, count: markers.count))
        if ["mic", "headphones", "double", "muteDouble"].contains(name) {
            #expect(local == ["purple", "folder", "office", "tomorrow"])
        }
        if ReproEnvironment.env["LV_REFERENCE_REDUCTION"] == "1" && ReproEnvironment.env["LV_ECHO_PARITY"] == "1" {
            if !["repeat", "muteRepeat"].contains(name) { #expect(counts(mic) == [0, 0, 0, 0]) }
            if ["quiet", "muteQuiet", "soft", "muteSoft", "probeQuiet", "probeDrift"].contains(name) {
                #expect(local == ["purple", "folder", "office", "tomorrow"])
            }
            if ["reply", "muteReply", "clearReply", "muteClearReply", "probeShort"].contains(name) {
                #expect(local == ["yes"])
            }
        }
        if name == "muteAfter" { #expect(local == ["yes"]) }
        if name == "muteRepeat" { #expect(counts(mic) == [1, 1, 1, 1]) }
        if ReproEnvironment.env["LV_ECHO_PARITY"] == "1", ReproEnvironment.env["LV_ECHO_RAW"] != "1" {
            if name == "repeat" { #expect(counts(mic) == [1, 1, 1, 1]) }
            if ["bleed", "lead", "late", "muteMiddle"].contains(name) { #expect(mic.isEmpty) }
        }
        let enabled = (ReproEnvironment.env["LV_ECHO_EXPERIMENT"] == "1" || ReproEnvironment.env["LV_ECHO_PARITY"] == "1")
            && ReproEnvironment.env["LV_ECHO_RAW"] != "1"
        if ["mute", "muteLead", "muteLate", "muteOther", "muteAfter"].contains(name) {
            #expect(counts(mic) == Array(repeating: enabled ? 0 : 1, count: markers.count))
        }
        if name == "mutePrefix" || name == "muteSuffix" { #expect(mic.isEmpty == enabled) }
        print("REPLAY \(name) \(path) mic=\(counts(mic)) system=\(counts(system)) local=\(local) micSegments=\(segments.filter { $0.source == .microphone }.count)")
    }
}

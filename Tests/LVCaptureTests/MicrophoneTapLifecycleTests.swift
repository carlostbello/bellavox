import AVFAudio
import Foundation
import LVCore
import Testing
@testable import LVCapture

@Suite struct MicrophoneTapLifecycleTests {
    @Test func changingHardwareRejectsStaleOutputBeforeInstall() throws {
        let hardware = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let output = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        var tap = MicrophoneTapLifecycle()
        var calls: [String] = []
        #expect(throws: CaptureError.noInputDevice) {
            try tap.activate(hardware: hardware, output: output, seconds: 1,
                             install: { _ in calls.append("install") }, start: { calls.append("start") },
                             remove: { calls.append("remove") }, stop: { calls.append("stop") })
        }
        #expect(calls == ["stop"])
        #expect(!tap.installed)
    }

    @Test func failuresDuringRetapUnwindOnlyOwnedResources() throws {
        let formats = try [16_000.0, 48_000.0].map { rate in
            try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        }
        for iteration in 0..<512 {
            var tap = MicrophoneTapLifecycle()
            let format = formats[iteration % 2]
            var calls: [String] = []
            func activate(failure: String?) throws -> StampedSampleRing {
                try tap.activate(hardware: format, output: format, seconds: 0.1,
                    install: { _ in
                        calls.append("install")
                        if failure == "install" { throw NSError(domain: "private-device", code: -50) }
                    }, start: {
                        calls.append("start")
                        if failure == "start" { throw NSError(domain: "private-device", code: -50) }
                    }, remove: { calls.append("remove") }, stop: { calls.append("stop") })
            }
            if iteration % 4 >= 2 {
                _ = try activate(failure: nil)
                let other = formats[(iteration + 1) % 2]
                #expect(tap.canResume(hardware: format, output: format))
                #expect(!tap.canResume(hardware: other, output: format))
                #expect(!tap.canResume(hardware: other, output: other))
                #expect(throws: CaptureError.engineStartFailed(status: -1)) { try activate(failure: nil) }
                #expect(calls == ["install", "start"])
                tap.detach { calls.append("remove") }
                #expect(!tap.canResume(hardware: format, output: format))
                calls.removeAll()
            }
            let installFails = iteration.isMultiple(of: 2)
            #expect(throws: CaptureError.engineStartFailed(status: -50)) {
                try activate(failure: installFails ? "install" : "start")
            }
            tap.detach { calls.append("unexpected removal") }
            #expect(!tap.installed)
            #expect(calls == (installFails ? ["install", "stop"] : ["install", "start", "remove", "stop"]))
        }
    }
}

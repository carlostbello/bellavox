import Foundation
import LVCore
import LVTestSupport
import Testing
@testable import LVCapture

/// Offline AVAudioConverter + assembler math. No devices, no TCC.
@Suite struct CanonicalPipelineTests {
    @Test func downmixAverageAndChannelSelection() {
        // 3 frames, 2 channels, channel-major: L = [1,1,1], R = [0,0,0]
        let channelMajor: [Float] = [1, 1, 1, 0, 0, 0]
        #expect(CanonicalResampler.downmix(channelMajor, channels: 2, frames: 3, interleaved: false, mode: .average) == [0.5, 0.5, 0.5])
        #expect(CanonicalResampler.downmix(channelMajor, channels: 2, frames: 3, interleaved: false, mode: .channel(0)) == [1, 1, 1])
        // Interleaved: L R L R L R
        let interleaved: [Float] = [1, 0, 1, 0, 1, 0]
        #expect(CanonicalResampler.downmix(interleaved, channels: 2, frames: 3, interleaved: true, mode: .channel(1)) == [0, 0, 0])
        #expect(CanonicalResampler.downmix([.nan, 1], channels: 1, frames: 2, interleaved: false, mode: .average) == [0, 1])
    }

    @Test func passThroughAt16k() throws {
        let r = try CanonicalResampler(inputSampleRate: 16_000)
        #expect(r.isPassThrough)
        let input = Signals.sine(frequency: 440, seconds: 0.1)
        #expect(try r.process(input) == input)
        #expect(try r.flush().isEmpty)
    }

    @Test(arguments: [48_000.0, 44_100.0, 24_000.0])
    func resamplesToCanonicalLength(rate: Double) throws {
        let r = try CanonicalResampler(inputSampleRate: rate)
        let frames = Int(rate) // one second
        let input = (0..<frames).map { Float(0.5 * sin(2 * Double.pi * 1_000 * Double($0) / rate)) }
        var out: [Float] = []
        var i = 0
        while i < frames { // device-like 512-frame blocks
            let n = min(512, frames - i)
            out += try r.process(Array(input[i..<(i + n)]))
            i += n
        }
        out += try r.flush()
        #expect(abs(out.count - 16_000) <= 32)
        // Energy preserved (1 kHz is well inside the 8 kHz band): RMS of a 0.5 sine ~ 0.354.
        let rms = LevelMeter.rms(out[1_000..<15_000])
        #expect(abs(rms - 0.3536) < 0.02)
    }

    @Test func resamplerOutputIsTimeAligned() throws {
        // An impulse at input frame 4800 (100 ms at 48 kHz) must land near output sample 1600.
        let r = try CanonicalResampler(inputSampleRate: 48_000)
        var input = [Float](repeating: 0, count: 48_000)
        input[4_800] = 1
        var out = try r.process(input)
        out += try r.flush()
        let peak = out.indices.max { abs(out[$0]) < abs(out[$1]) } ?? -1
        #expect(abs(peak - 1_600) <= 4, "converter priming offset must be compensated (peak at \(peak))")
    }

    @Test func assemblerPlacesSamplesOnHostTimeline() throws {
        let assembler = CanonicalStreamAssembler()
        let start = HostTime(nanos: 50_000_000_000)
        let block = [Float](repeating: 0.1, count: 160)
        var all: [CanonicalStreamEvent] = []
        for k in 0..<3 {
            let host = start.adding(seconds: Double(k) * 0.01)
            all += try assembler.ingest(stamp(host, frames: 160, rate: 16_000), samples: block, fallbackNow: host)
        }
        #expect(all.count == 3)
        guard case .samples(_, let firstStart, let firstStarts) = all[0],
              case .samples(_, let thirdStart, let thirdStarts) = all[2] else {
            Issue.record("expected samples")
            return
        }
        #expect(firstStart == start)
        #expect(firstStarts)
        #expect(!thirdStarts)
        #expect(thirdStart == SampleClock.time(ofIndex: 320, origin: start))
    }

    @Test func assemblerRecordsGapOnHostTimeJump() throws {
        let assembler = CanonicalStreamAssembler()
        let start = HostTime(nanos: 50_000_000_000)
        let block = [Float](repeating: 0.1, count: 160)
        _ = try assembler.ingest(stamp(start, frames: 160, rate: 16_000), samples: block, fallbackNow: start)
        let later = start.adding(seconds: 0.51) // 500 ms missing after the first 10 ms block
        let events = try assembler.ingest(stamp(later, frames: 160, rate: 16_000), samples: block, fallbackNow: later)
        let gaps = events.compactMap { e -> TimelineGap? in if case .gap(let g) = e { return g } else { return nil } }
        #expect(gaps == [TimelineGap(start: start.adding(seconds: 0.01), end: later, reason: .interrupted)])
        let segmentStarts = events.compactMap { e -> HostTime? in
            if case .samples(_, let s, true) = e { return s } else { return nil }
        }
        #expect(segmentStarts == [later])
    }

    @Test func assemblerFlagsProducerOverflow() throws {
        let assembler = CanonicalStreamAssembler()
        let start = HostTime(nanos: 50_000_000_000)
        let block = [Float](repeating: 0.1, count: 160)
        _ = try assembler.ingest(stamp(start, frames: 160, rate: 16_000), samples: block, droppedBlocks: 0, fallbackNow: start)
        let later = start.adding(seconds: 0.02)
        let events = try assembler.ingest(stamp(later, frames: 160, rate: 16_000), samples: block, droppedBlocks: 1, fallbackNow: later)
        #expect(events.contains(.gap(TimelineGap(start: start.adding(seconds: 0.01), end: later, reason: .overflow))))
    }

    @Test func assemblerDrainsRing() throws {
        let ring = StampedSampleRing(sampleCapacity: 4_096)
        let host = HostTime(nanos: 9_000_000_000)
        let samples = [Float](repeating: 0.2, count: 320) // 160 frames x 2 channels, channel-major
        samples.withUnsafeBufferPointer { ring.samples.stage($0.baseAddress!, count: 320) }
        ring.commit(sampleCount: 320, stamp: BlockStamp(hostTicks: host.machTicks, sampleRate: 16_000, frameCount: 160, channelCount: 2))
        let events = try CanonicalStreamAssembler().drain(ring, now: host)
        guard case .samples(let out, _, _) = events.first else {
            Issue.record("expected samples")
            return
        }
        #expect(out.count == 160)
        #expect(out.allSatisfy { abs($0 - 0.2) < 1e-6 })
    }

    private func stamp(_ host: HostTime, frames: Int, rate: Double, channels: Int = 1) -> BlockStamp {
        BlockStamp(hostTicks: host.machTicks, sampleRate: rate, frameCount: UInt32(frames), channelCount: UInt16(channels))
    }
}

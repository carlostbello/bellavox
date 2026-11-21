import LVCore
import Testing
@testable import LVCapture

@Suite struct MuteExcisorTests {
    let origin = HostTime(nanos: 10_000_000_000)

    /// Sample i has value Float(i), so survivors identify themselves.
    func ramp(_ n: Int) -> [Float] { (0..<n).map { Float($0) } }
    func t(_ sampleIndex: Int) -> HostTime { SampleClock.time(ofIndex: sampleIndex, origin: origin) }

    @Test func sampleClockRoundTrips() {
        for i in [0, 1, 2, 15_999, 16_000, 1_234_567] {
            #expect(SampleClock.index(of: t(i), origin: origin) == i)
        }
        // 62.5 us per sample at 16 kHz: one nanosecond past sample 1 rounds up to sample 2.
        #expect(SampleClock.index(of: HostTime(nanos: t(1).nanos + 1), origin: origin) == 2)
        #expect(SampleClock.index(of: HostTime(nanos: origin.nanos - 5), origin: origin) == 0)
    }

    @Test func sampleClockHandlesNonIntegralRates() {
        for i in [0, 1, 7, 44_099, 44_100, 9_999_999] {
            let time = SampleClock.time(ofIndex: i, origin: origin, sampleRate: 44_100)
            #expect(SampleClock.index(of: time, origin: origin, sampleRate: 44_100) == i)
        }
    }

    @Test func removesHalfOpenRange() {
        let r = MuteExcisor.excise(ramp(100), start: origin, ranges: [MuteRange(start: t(10), end: t(20))])
        #expect(r.samples.count == 90)
        #expect(!r.samples.contains { $0 >= 10 && $0 < 20 })
        #expect(r.samples.contains(9))
        #expect(r.samples.contains(20)) // end is exclusive
        #expect(r.excised == [MuteRange(start: t(10), end: t(20))])
        #expect(r.removedSampleCount == 10)
    }

    @Test func mergesOverlappingAndAdjacentRanges() {
        let ranges = [
            MuteRange(start: t(30), end: t(40)),
            MuteRange(start: t(10), end: t(25)),
            MuteRange(start: t(20), end: t(30)), // overlaps first, touches the 30..40 range
        ]
        let r = MuteExcisor.excise(ramp(100), start: origin, ranges: ranges)
        #expect(r.excised == [MuteRange(start: t(10), end: t(40))])
        #expect(r.samples.count == 70)
        #expect(!r.samples.contains { $0 >= 10 && $0 < 40 })
    }

    @Test func openEndedIntervalRunsToEndOfBlock() {
        let r = MuteExcisor.excise(ramp(100), start: origin, intervals: [MuteInterval(start: t(60), end: nil)])
        #expect(r.samples == ramp(60))
        #expect(r.excised == [MuteRange(start: t(60), end: t(100))])
    }

    @Test func rangesOutsideBlockAreIgnoredOrClamped() {
        let before = MuteRange(start: HostTime(nanos: origin.nanos - 1_000_000), end: t(5))
        let after = MuteRange(start: t(200), end: t(300))
        let r = MuteExcisor.excise(ramp(100), start: origin, ranges: [before, after])
        #expect(r.samples == Array(ramp(100)[5...]))
        #expect(r.excised == [MuteRange(start: origin, end: t(5))])
    }

    @Test func boundaryRoundingIsConsistent() {
        // A mute that starts 1 ns after sample 10's timestamp must keep sample 10.
        let start = HostTime(nanos: t(10).nanos + 1)
        let end = HostTime(nanos: t(20).nanos + 1) // covers sample 20 (its timestamp < end)
        let r = MuteExcisor.excise(ramp(100), start: origin, ranges: [MuteRange(start: start, end: end)])
        #expect(r.samples.contains(10))
        #expect(!r.samples.contains(11))
        #expect(!r.samples.contains(20))
        #expect(r.samples.contains(21))
    }

    @Test func emptyAndFullyMuted() {
        #expect(MuteExcisor.excise([], start: origin, ranges: [MuteRange(start: t(0), end: t(5))]).samples.isEmpty)
        let all = MuteExcisor.excise(ramp(50), start: origin, intervals: [MuteInterval(start: origin, end: nil)])
        #expect(all.samples.isEmpty)
        #expect(all.removedSampleCount == 50)
        let none = MuteExcisor.excise(ramp(50), start: origin, ranges: [])
        #expect(none.samples == ramp(50))
        #expect(none.excised.isEmpty)
    }

    @Test func zeroLengthRangeRemovesNothing() {
        let r = MuteExcisor.excise(ramp(10), start: origin, ranges: [MuteRange(start: t(4), end: t(4))])
        #expect(r.samples == ramp(10))
    }

    @Test func hostTimeConversionAcrossTimebases() {
        // HostTime(machTicks:) is exercised by LVCore; here: large offsets do not overflow.
        let far = HostTime(nanos: origin.nanos + 3_600_000_000_000) // one hour later
        #expect(SampleClock.index(of: far, origin: origin) == 3_600 * 16_000)
    }
}

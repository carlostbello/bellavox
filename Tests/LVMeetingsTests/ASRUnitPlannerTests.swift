import LVCore
import LVMeetings
import Testing

@Suite struct ASRUnitPlannerTests {
    @Test func shortTrackIsOneUnit() {
        let samples = [Float](repeating: 0.1, count: 16_000 * 10)
        #expect(ASRUnitPlanner.units(samples: samples) == [0..<samples.count])
    }

    @Test func unitsAreBoundedContiguousAndComplete() {
        let samples = (0..<(16_000 * 125)).map { i in Float((i % 97)) / 97 - 0.5 }
        let units = ASRUnitPlanner.units(samples: samples)
        #expect(units.first?.lowerBound == 0)
        #expect(units.last?.upperBound == samples.count)
        for (a, b) in zip(units, units.dropFirst()) { #expect(a.upperBound == b.lowerBound) }
        for u in units { #expect(u.count <= 16_000 * 30) }
        #expect(units.count >= 5)
    }

    @Test func cutLandsInTheQuietRegion() {
        // 40 s of tone with a 300 ms silence at 27.0-27.3 s: the first cut must fall inside it.
        var samples = [Float](repeating: 0.5, count: 16_000 * 40)
        for i in (16_000 * 27)..<(16_000 * 27 + 4_800) { samples[i] = 0 }
        let units = ASRUnitPlanner.units(samples: samples)
        let cut = units[0].upperBound
        #expect(cut >= 16_000 * 27 && cut <= 16_000 * 27 + 4_800)
    }

    @Test func emptyTrackHasNoUnits() {
        #expect(ASRUnitPlanner.units(samples: []).isEmpty)
    }
}

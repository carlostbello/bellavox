import Foundation
import LVCore
@testable import LVStorage
import LVTestSupport
import Testing

@Suite("Track placement math")
struct TrackPlacementTests {
    @Test func contiguousChunk() {
        #expect(TrackPlacement.plan(cursor: 1600, chunkStart: 1600, chunkCount: 160) == TrackPlacement.Plan(zeroFill: 0, skip: 0, count: 160))
    }

    @Test func jitterWithinToleranceIsContiguous() {
        #expect(TrackPlacement.plan(cursor: 1600, chunkStart: 1620, chunkCount: 160) == TrackPlacement.Plan(zeroFill: 0, skip: 0, count: 160))
        #expect(TrackPlacement.plan(cursor: 1600, chunkStart: 1580, chunkCount: 160) == TrackPlacement.Plan(zeroFill: 0, skip: 0, count: 160))
    }

    @Test func forwardGapIsZeroFilled() {
        let plan = TrackPlacement.plan(cursor: 16_000, chunkStart: 48_000, chunkCount: 160)
        #expect(plan == TrackPlacement.Plan(zeroFill: 32_000, skip: 0, count: 160))
        #expect(plan.cursor(after: 16_000) == 48_160)
    }

    @Test func overlapIsTrimmed() {
        #expect(TrackPlacement.plan(cursor: 16_000, chunkStart: 15_000, chunkCount: 1_600) == TrackPlacement.Plan(zeroFill: 0, skip: 1_000, count: 600))
    }

    @Test func fullyOverlappedChunkIsDropped() {
        #expect(TrackPlacement.plan(cursor: 16_000, chunkStart: 10_000, chunkCount: 1_600) == TrackPlacement.Plan(zeroFill: 0, skip: 1_600, count: 0))
    }

    @Test func samplesBeforeOriginAreDropped() {
        #expect(TrackPlacement.plan(cursor: 0, chunkStart: -1_000, chunkCount: 1_600) == TrackPlacement.Plan(zeroFill: 0, skip: 1_000, count: 600))
        #expect(TrackPlacement.plan(cursor: 0, chunkStart: -5_000, chunkCount: 1_600) == TrackPlacement.Plan(zeroFill: 0, skip: 1_600, count: 0))
    }

    @Test func sampleIndexFromHostTime() {
        let origin = HostTime(nanos: 10_000_000_000)
        #expect(TrackPlacement.sampleIndex(of: origin.adding(seconds: 2.5), origin: origin) == 40_000)
        #expect(TrackPlacement.sampleIndex(of: HostTime(nanos: 9_000_000_000), origin: origin) == -16_000)
    }
}

@Suite("CAF track format and writer")
struct CAFTrackTests {
    @Test func headerLayout() throws {
        let header = CAFFormat.header()
        #expect(header.count == CAFFormat.headerSize)
        let info = try CAFFormat.parse(header)
        #expect(info.sampleRate == 16_000)
        #expect(info.channels == 1)
        #expect(info.bitsPerChannel == 16)
        #expect(info.littleEndian)
        #expect(info.dataOffset == CAFFormat.headerSize)
        #expect(info.frameCount == 0)
        #expect(info.openEnded)
    }

    @Test func encodeDecodeRoundTrip() throws {
        let samples: [Float] = [0, 0.5, -0.5, 1, -1, 2, -2, .nan]
        let file = CAFFormat.header() + CAFFormat.encode(samples)
        let decoded = try CAFFormat.decode(file)
        #expect(decoded.count == samples.count)
        let expected: [Float] = [0, 0.5, -0.5, 1, -1, 1, -1, 0]
        for (a, b) in zip(decoded, expected) { #expect(abs(a - b) < 1.0 / 16_000) }
    }

    @Test func openEndedFileWithPartialTrailingSampleIsReadable() throws {
        // Simulates kill -9 mid-write: size -1 and an odd trailing byte.
        var file = CAFFormat.header() + CAFFormat.encode([Float](repeating: 0.25, count: 10))
        file.append(0x7F)
        let info = try CAFFormat.parse(file)
        #expect(info.openEnded)
        #expect(info.frameCount == 10)
    }

    @Test func explicitDataSizeIsRespected() throws {
        var file = CAFFormat.header() + CAFFormat.encode([Float](repeating: 0.1, count: 10))
        file.replaceSubrange(Int(CAFFormat.dataSizeOffset)..<Int(CAFFormat.dataSizeOffset) + 8, with: CAFFormat.dataSizeField(frames: 4))
        let info = try CAFFormat.parse(file)
        #expect(!info.openEnded)
        #expect(info.frameCount == 4)
    }

    @Test func rejectsNonCAF() {
        #expect(thrownStorageError { _ = try CAFFormat.parse(Data("RIFF0000WAVE".utf8)) } == StorageError.corrupt("not a CAF file"))
    }

    @Test func writerPlacesChunksByHostTime() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let url = root.url.appendingPathComponent("t.caf")
        let origin = HostTime(nanos: 5_000_000_000)
        let writer = try CAFTrackWriter(url: url, source: .microphone, origin: origin)
        // 0.0-0.1 s, then a 0.2 s gap, then 0.3-0.4 s, then an overlapping chunk starting at 0.35 s.
        try await writer.append(PCMChunk(samples: [Float](repeating: 0.5, count: 1_600), start: origin))
        try await writer.mark(TimelineGap(start: origin.adding(seconds: 0.1), end: origin.adding(seconds: 0.3), reason: .deviceChanged))
        try await writer.append(PCMChunk(samples: [Float](repeating: -0.5, count: 1_600), start: origin.adding(seconds: 0.3)))
        try await writer.append(PCMChunk(samples: [Float](repeating: 0.25, count: 1_600), start: origin.adding(seconds: 0.35)))
        let summary = try await writer.close()
        #expect(summary.sampleCount == 1_600 + 3_200 + 1_600 + 800)
        #expect(summary.gaps.count == 1)

        let samples = try CAFFormat.decode(Data(contentsOf: url))
        #expect(samples.count == Int(summary.sampleCount))
        #expect(abs(samples[0] - 0.5) < 0.001)
        #expect(samples[1_600] == 0)           // zero-filled gap
        #expect(samples[4_799] == 0)
        #expect(abs(samples[4_800] + 0.5) < 0.001)
        #expect(abs(samples[6_399] + 0.5) < 0.001)
        #expect(abs(samples[6_400] - 0.25) < 0.001) // trimmed overlap continues at the cursor
        #expect(try CAFFormat.parse(Data(contentsOf: url)).openEnded == false)
        #expect(posixPermissions(url) == 0o600)
    }

    @Test func unclosedTrackIsReadableAndResumable() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let url = root.url.appendingPathComponent("t.caf")
        let origin = HostTime(nanos: 1_000_000_000)
        do {
            let writer = try CAFTrackWriter(url: url, source: .systemAudio, origin: origin, syncIntervalSamples: 100)
            try await writer.append(PCMChunk(samples: Signals.sine(frequency: 440, seconds: 0.5), start: origin))
            // Not closed: emulate a crash. The data chunk is still open-ended.
        }
        let crashed = try CAFFormat.parse(Data(contentsOf: url))
        #expect(crashed.openEnded)
        #expect(crashed.frameCount == 8_000)

        let resumed = try CAFTrackWriter(url: url, source: .systemAudio, origin: origin)
        #expect(await resumed.sampleCount == 8_000)
        try await resumed.append(PCMChunk(samples: [Float](repeating: 0.1, count: 1_600), start: origin.adding(seconds: 1.0)))
        let summary = try await resumed.close()
        #expect(summary.sampleCount == 16_000 + 1_600)
    }

    @Test func appendAfterCloseFails() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let writer = try CAFTrackWriter(url: root.url.appendingPathComponent("t.caf"), source: .microphone, origin: HostTime(nanos: 0))
        _ = try await writer.close()
        let err = await thrownStorageErrorAsync { try await writer.append(PCMChunk(samples: [0], start: HostTime(nanos: 0))) }
        #expect(err == StorageError.ioFailure("track closed"))
    }
}

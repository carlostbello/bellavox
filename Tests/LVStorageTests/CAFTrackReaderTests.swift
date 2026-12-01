import Foundation
import LVCore
@testable import LVStorage
import LVTestSupport
import Testing

@Suite struct CAFTrackReaderTests {
    /// Writes a closed track whose sample `i` encodes `i` (a ramp), so ranges are checkable.
    static func writeRamp(count: Int, to url: URL, close: Bool = true) async throws -> [Float] {
        let origin = HostTime(nanos: 1_000_000_000)
        let samples = (0..<count).map { Float($0 % 20_000) / 32_768 }
        let writer = try CAFTrackWriter(url: url, source: .microphone, origin: origin)
        try await writer.append(PCMChunk(samples: samples, start: origin))
        if close { _ = try await writer.close() }
        return try CAFFormat.decode(Data(contentsOf: url)) // reference decode
    }

    @Test func readRangeMatchesTheFullDecode() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let url = root.url.appendingPathComponent("t.caf")
        let reference = try await Self.writeRamp(count: 48_000, to: url)

        let reader = try CAFTrackReader(url: url)
        #expect(reader.frameCount == 48_000)
        #expect(try reader.readRange(startFrame: 0, count: 10) == Array(reference[0..<10]))
        #expect(try reader.readRange(startFrame: 16_000, count: 1_600) == Array(reference[16_000..<17_600]))
        #expect(try reader.read(frames: 47_990..<48_000) == Array(reference[47_990..<48_000]))
    }

    @Test func rangesAreClampedToTheTrack() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let url = root.url.appendingPathComponent("t.caf")
        let reference = try await Self.writeRamp(count: 1_000, to: url)
        let reader = try CAFTrackReader(url: url)
        #expect(try reader.readRange(startFrame: 900, count: 500) == Array(reference[900..<1_000]))
        #expect(try reader.readRange(startFrame: 1_000, count: 10).isEmpty)
        #expect(try reader.readRange(startFrame: 5_000, count: 10).isEmpty)
        #expect(try reader.readRange(startFrame: -5, count: 3) == Array(reference[0..<3]))
        #expect(try reader.readRange(startFrame: 0, count: 0).isEmpty)
    }

    @Test func readsAnUnclosedTrackLeftByACrash() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let url = root.url.appendingPathComponent("t.caf")
        let reference = try await Self.writeRamp(count: 8_000, to: url, close: false)
        let reader = try CAFTrackReader(url: url)
        #expect(reader.info.openEnded)
        #expect(reader.frameCount == 8_000)
        #expect(try reader.readRange(startFrame: 7_000, count: 1_000) == Array(reference[7_000..<8_000]))
    }

    @Test func windowedIterationCoversTheTrackOnce() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let url = root.url.appendingPathComponent("t.caf")
        let reference = try await Self.writeRamp(count: 10_500, to: url)
        let reader = try CAFTrackReader(url: url)
        var starts: [Int64] = []
        var joined: [Float] = []
        try reader.forEachWindow(of: 4_000) { start, window in
            #expect(window.count <= 4_000)
            starts.append(start)
            joined += window
        }
        #expect(starts == [0, 4_000, 8_000])
        #expect(joined == reference)
    }

    @Test func rejectsNonCAFAndMissingFiles() throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let bogus = root.url.appendingPathComponent("bogus.caf")
        try Data("RIFF0000WAVE".utf8).write(to: bogus)
        #expect(thrownStorageError { _ = try CAFTrackReader(url: bogus) } == StorageError.corrupt("not a CAF file"))
        #expect(thrownStorageError { _ = try CAFTrackReader(url: root.url.appendingPathComponent("absent.caf")) } == StorageError.ioFailure("track not readable"))
    }

    @Test func headerPrefixParseUsesTheFileLength() throws {
        let header = CAFFormat.header()
        let info = try CAFFormat.parse(header, totalLength: header.count + 2 * 1_234 + 1) // + partial sample
        #expect(info.frameCount == 1_234)
        #expect(info.dataOffset == CAFFormat.headerSize)
    }

    @Test func fileStoreServesWindowedTrackReads() async throws {
        let root = try TempRoot()
        defer { root.cleanup() }
        let store = FileMeetingStore(paths: root.paths)
        let origin = HostTime(nanos: 2_000_000_000)
        let header = MeetingHeader(title: "Ranged", origin: origin, sources: [.microphone])
        try await store.create(header)
        let writer = try await store.trackWriter(header.id, source: .microphone, origin: origin)
        try await writer.append(PCMChunk(samples: Signals.sine(frequency: 220, seconds: 1), start: origin))
        _ = try await writer.close()

        let full = try await store.readTrack(header.id, source: .microphone)
        #expect(try await store.readTrack(header.id, source: .microphone, frames: 4_000..<6_000) == Array(full[4_000..<6_000]))
        #expect(try await store.readTrack(header.id, source: .microphone, frames: 15_000..<99_999) == Array(full[15_000...]))
        let missing = await thrownStorageErrorAsync { _ = try await store.readTrack(header.id, source: .systemAudio, frames: 0..<10) }
        #expect(missing == StorageError.notFound("track systemAudio"))
    }
}

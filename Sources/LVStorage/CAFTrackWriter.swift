import Foundation
import LVCore

/// Writes one canonical meeting track (16 kHz mono Int16 CAF) with samples placed by host time
/// relative to the meeting origin (see `TrackPlacement`).
///
/// Durability: the CAF `data` chunk stays open-ended (`-1`) until `close()`, so the file is
/// readable after a crash at any point; the file is `fsync`ed every `syncIntervalSamples`
/// samples (default 5 s of audio). If the file already exists (recovery after a crash), writing
/// resumes after the existing samples instead of overwriting them.
public actor CAFTrackWriter: TrackWriting {
    public static let defaultSyncIntervalSamples: Int64 = 5 * 16_000
    /// Refuse forward jumps larger than this (a broken timestamp would otherwise fill the disk).
    public static let maxZeroFillSamples: Int64 = 24 * 3600 * 16_000
    static let zeroBlockSamples = 16_000

    public let url: URL
    public let source: CaptureSourceID
    public let origin: HostTime
    public let toleranceSamples: Int64
    public let syncIntervalSamples: Int64

    private var handle: FileHandle?
    private var cursor: Int64
    private var sinceSync: Int64 = 0
    private var gaps: [TimelineGap] = []

    public init(url: URL, source: CaptureSourceID, origin: HostTime,
                toleranceSamples: Int64 = TrackPlacement.defaultToleranceSamples,
                syncIntervalSamples: Int64 = CAFTrackWriter.defaultSyncIntervalSamples) throws {
        self.url = url
        self.source = source
        self.origin = origin
        self.toleranceSamples = toleranceSamples
        self.syncIntervalSamples = max(1, syncIntervalSamples)

        let fm = FileManager.default
        try AtomicFile.ensureDirectory(url.deletingLastPathComponent())
        var existingFrames: Int64 = 0
        if fm.fileExists(atPath: url.path) {
            let data: Data
            do {
                data = try Data(contentsOf: url, options: .mappedIfSafe)
            } catch {
                throw StorageError.ioFailure("track not readable")
            }
            let info = try CAFFormat.parse(data)
            guard info.sampleRate == CanonicalAudio.sampleRate else { throw StorageError.corrupt("unexpected sample rate") }
            existingFrames = info.frameCount
            // Only our own fixed header layout is resumable; the data size field must sit at
            // `dataSizeOffset` (12 bytes before the samples).
            guard info.dataOffset >= 12, UInt64(info.dataOffset - 12) == CAFFormat.dataSizeOffset else {
                throw StorageError.corrupt("unexpected track header layout")
            }
            let validEnd = UInt64(info.dataOffset) + UInt64(existingFrames) * UInt64(CAFFormat.bytesPerFrame)
            do {
                let h = try FileHandle(forUpdating: url)
                try h.truncate(atOffset: validEnd)            // drop a trailing partial sample
                try h.seek(toOffset: CAFFormat.dataSizeOffset)
                try h.write(contentsOf: CAFFormat.header().subdata(in: Int(CAFFormat.dataSizeOffset)..<Int(CAFFormat.dataSizeOffset) + 8))
                _ = try h.seekToEnd()
                self.handle = h
            } catch {
                throw StorageError.ioFailure("track reopen failed")
            }
        } else {
            guard fm.createFile(atPath: url.path, contents: CAFFormat.header(), attributes: [.posixPermissions: NSNumber(value: Int16(0o600))]) else {
                throw StorageError.ioFailure("track create failed")
            }
            do {
                let h = try FileHandle(forWritingTo: url)
                _ = try h.seekToEnd()
                self.handle = h
            } catch {
                throw StorageError.ioFailure("track open failed")
            }
        }
        self.cursor = existingFrames
    }

    /// Samples written so far (track length).
    public var sampleCount: Int64 { cursor }

    public func append(_ chunk: PCMChunk) async throws {
        guard let handle else { throw StorageError.ioFailure("track closed") }
        let start = TrackPlacement.sampleIndex(of: chunk.start, origin: origin)
        let plan = TrackPlacement.plan(cursor: cursor, chunkStart: start, chunkCount: chunk.samples.count, toleranceSamples: toleranceSamples)
        guard plan.zeroFill <= Self.maxZeroFillSamples else { throw StorageError.corrupt("timestamp jump too large") }
        do {
            var remainingZeros = plan.zeroFill
            while remainingZeros > 0 {
                let n = Int(min(remainingZeros, Int64(Self.zeroBlockSamples)))
                try handle.write(contentsOf: Data(count: n * CAFFormat.bytesPerFrame))
                remainingZeros -= Int64(n)
            }
            if plan.count > 0 {
                let slice = chunk.samples[plan.skip..<(plan.skip + plan.count)]
                try handle.write(contentsOf: CAFFormat.encode(slice))
            }
        } catch {
            throw StorageError.ioFailure("track write failed")
        }
        let written = plan.zeroFill + Int64(plan.count)
        cursor += written
        sinceSync += written
        if sinceSync >= syncIntervalSamples {
            sinceSync = 0
            try? handle.synchronize()
        }
    }

    /// Records a gap. The zero-fill happens when the next chunk arrives after the gap.
    public func mark(_ gap: TimelineGap) async throws {
        gaps.append(gap)
    }

    public func close() async throws -> TrackSummary {
        if let handle {
            do {
                try handle.synchronize()
                try handle.seek(toOffset: CAFFormat.dataSizeOffset)
                try handle.write(contentsOf: CAFFormat.dataSizeField(frames: cursor))
                try handle.synchronize()
                try handle.close()
            } catch {
                self.handle = nil
                throw StorageError.ioFailure("track close failed")
            }
            self.handle = nil
        }
        return TrackSummary(source: source, sampleCount: cursor, gaps: gaps)
    }
}

/// Windowed reader for a canonical track: parses only the header, then decodes just the frames
/// asked for, so finalizing a multi-hour meeting never needs the whole track as Float32 at once
/// (a 2 h track is ~230 MB on disk but ~460 MB decoded).
///
/// Reads go through a `FileHandle` (not a memory map), so a file truncated underneath the reader
/// yields a short read instead of a crash. The frame count is fixed when the reader is opened;
/// open a new reader to see samples appended later. Not thread-safe; confine to one task.
public final class CAFTrackReader {
    /// Bytes read up front to locate the `data` chunk (our own header is 68 bytes).
    static let headerProbeBytes = 64 * 1024

    public let url: URL
    public let info: CAFFormat.Info
    private let handle: FileHandle

    public init(url: URL, expectedSampleRate: Double = CanonicalAudio.sampleRate) throws {
        self.url = url
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw StorageError.ioFailure("track not readable")
        }
        do {
            let length = try handle.seekToEnd()
            try handle.seek(toOffset: 0)
            let prefix = try handle.read(upToCount: Self.headerProbeBytes) ?? Data()
            let info = try CAFFormat.parse(prefix, totalLength: Int(clamping: length))
            guard info.sampleRate == expectedSampleRate else { throw StorageError.corrupt("unexpected sample rate") }
            self.info = info
        } catch let error as StorageError {
            try? handle.close()
            throw error
        } catch {
            try? handle.close()
            throw StorageError.ioFailure("track not readable")
        }
        self.handle = handle
    }

    deinit {
        try? handle.close()
    }

    /// Whole frames in the track.
    public var frameCount: Int64 { info.frameCount }

    /// Decodes up to `count` frames starting at `startFrame`, clamped to the track (an
    /// out-of-range start returns an empty array).
    public func readRange(startFrame: Int64, count: Int) throws -> [Float] {
        let start = max(0, startFrame)
        guard count > 0, start < info.frameCount else { return [] }
        let frames = Int(min(Int64(count), info.frameCount - start))
        let offset = UInt64(info.dataOffset) + UInt64(start) * UInt64(CAFFormat.bytesPerFrame)
        let data: Data
        do {
            try handle.seek(toOffset: offset)
            data = try handle.read(upToCount: frames * CAFFormat.bytesPerFrame) ?? Data()
        } catch {
            throw StorageError.ioFailure("track read failed")
        }
        return CAFFormat.decodeSamples(data, count: frames, littleEndian: info.littleEndian)
    }

    /// Decodes `frames` (a half-open frame range), clamped to the track.
    public func read(frames: Range<Int>) throws -> [Float] {
        try readRange(startFrame: Int64(frames.lowerBound), count: frames.count)
    }

    /// Calls `body` with consecutive windows of at most `windowFrames` frames (and each window's
    /// first frame index), holding only one window in memory at a time.
    public func forEachWindow(of windowFrames: Int, _ body: (_ startFrame: Int64, _ samples: [Float]) throws -> Void) throws {
        let window = max(1, windowFrames)
        var start: Int64 = 0
        while start < info.frameCount {
            let samples = try readRange(startFrame: start, count: window)
            if samples.isEmpty { break }
            try body(start, samples)
            start += Int64(samples.count)
        }
    }
}

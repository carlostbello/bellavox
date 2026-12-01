import Foundation
import LVCore

/// Minimal Core Audio Format (CAF) codec for canonical tracks: 16 kHz, mono, 16-bit signed
/// little-endian linear PCM. Written by hand (no AVAudioFile) so the crash-recovery property is
/// explicit and unit-testable:
///
/// - While recording, the `data` chunk size is `-1`, which the CAF specification defines as
///   "extends to end of file". A process killed with `kill -9` therefore leaves a valid file
///   containing every sample that reached the disk. `close()` patches the real size.
/// - The reader accepts both forms and ignores a trailing partial sample.
///
/// Layout (68-byte header, all header fields big-endian):
/// `caff` v1 | `desc` chunk (32 B) | `data` chunk: size, editCount(UInt32), samples...
public enum CAFFormat {
    public static let headerSize = 68
    /// Byte offset of the `data` chunk's Int64 size field.
    public static let dataSizeOffset: UInt64 = 56
    public static let bytesPerFrame = 2
    static let kCAFLinearPCMFormatFlagIsFloat: UInt32 = 1
    static let kCAFLinearPCMFormatFlagIsLittleEndian: UInt32 = 2

    public struct Info: Sendable, Equatable {
        public let sampleRate: Double
        public let channels: Int
        public let bitsPerChannel: Int
        public let littleEndian: Bool
        /// Byte offset of the first sample.
        public let dataOffset: Int
        /// Whole frames present (respects an explicit data size; to EOF when the size is -1).
        public let frameCount: Int64
        /// True when the data chunk size is -1 (file was not closed cleanly).
        public let openEnded: Bool
    }

    /// Header for a canonical track with an open-ended (`-1`) data chunk.
    public static func header(sampleRate: Double = CanonicalAudio.sampleRate) -> Data {
        var d = Data(capacity: headerSize)
        d.append(contentsOf: Array("caff".utf8))
        appendBE(&d, UInt16(1))           // mFileVersion
        appendBE(&d, UInt16(0))           // mFileFlags
        d.append(contentsOf: Array("desc".utf8))
        appendBE(&d, UInt64(32))
        appendBE(&d, sampleRate.bitPattern)
        d.append(contentsOf: Array("lpcm".utf8))
        appendBE(&d, kCAFLinearPCMFormatFlagIsLittleEndian) // signed int, little-endian
        appendBE(&d, UInt32(bytesPerFrame))  // mBytesPerPacket
        appendBE(&d, UInt32(1))              // mFramesPerPacket
        appendBE(&d, UInt32(1))              // mChannelsPerFrame
        appendBE(&d, UInt32(16))             // mBitsPerChannel
        d.append(contentsOf: Array("data".utf8))
        appendBE(&d, UInt64(bitPattern: -1)) // size: to end of file
        appendBE(&d, UInt32(0))              // mEditCount
        return d
    }

    /// Big-endian bytes of a data-chunk size covering `frames` samples (+4 for mEditCount).
    public static func dataSizeField(frames: Int64) -> Data {
        var d = Data()
        appendBE(&d, UInt64(bitPattern: 4 + frames * Int64(bytesPerFrame)))
        return d
    }

    /// Parses a track header. `data` may be just a prefix of the file (enough to contain the
    /// `data` chunk header) when `totalLength` gives the full file size; frame counts are then
    /// computed against the file, not the prefix.
    public static func parse(_ data: Data, totalLength: Int? = nil) throws -> Info {
        let fileLength = max(data.count, totalLength ?? data.count)
        guard data.count >= 8, readTag(data, 0) == "caff" else { throw StorageError.corrupt("not a CAF file") }
        var offset = 8
        var sampleRate: Double?
        var channels = 0
        var bits = 0
        var littleEndian = false
        while offset + 12 <= data.count {
            let tag = readTag(data, offset)
            let rawSize = Int64(bitPattern: readBE64(data, offset + 4))
            let body = offset + 12
            if tag == "desc" {
                guard rawSize >= 32, body + 32 <= data.count else { throw StorageError.corrupt("short desc chunk") }
                sampleRate = Double(bitPattern: readBE64(data, body))
                guard readTag(data, body + 8) == "lpcm" else { throw StorageError.corrupt("not linear PCM") }
                let flags = readBE32(data, body + 12)
                guard flags & kCAFLinearPCMFormatFlagIsFloat == 0 else { throw StorageError.corrupt("float PCM unsupported") }
                littleEndian = flags & kCAFLinearPCMFormatFlagIsLittleEndian != 0
                channels = Int(readBE32(data, body + 24))
                bits = Int(readBE32(data, body + 28))
            } else if tag == "data" {
                guard let rate = sampleRate else { throw StorageError.corrupt("data before desc") }
                guard channels == 1, bits == 16 else { throw StorageError.corrupt("unsupported sample layout") }
                let samplesStart = body + 4
                guard samplesStart <= fileLength else { throw StorageError.corrupt("short data chunk") }
                let available = Int64(fileLength - samplesStart)
                let openEnded = rawSize < 0
                let bytes = openEnded ? available : min(available, max(0, rawSize - 4))
                return Info(sampleRate: rate, channels: channels, bitsPerChannel: bits, littleEndian: littleEndian,
                            dataOffset: samplesStart, frameCount: bytes / Int64(bytesPerFrame), openEnded: openEnded)
            }
            guard rawSize >= 0 else { throw StorageError.corrupt("open-ended non-data chunk") }
            let (next, overflow) = Int64(body).addingReportingOverflow(rawSize)
            guard !overflow else { throw StorageError.corrupt("chunk size overflow") }
            guard next <= Int64(data.count) else { break }
            offset = Int(next)
        }
        throw StorageError.corrupt("no data chunk")
    }

    /// Decodes a canonical track to Float32 samples in `[-1, 1)`.
    public static func decode(_ data: Data, expectedSampleRate: Double = CanonicalAudio.sampleRate) throws -> [Float] {
        let info = try parse(data)
        guard info.sampleRate == expectedSampleRate else { throw StorageError.corrupt("unexpected sample rate") }
        return decodeSamples(data, byteOffset: info.dataOffset, count: Int(info.frameCount), littleEndian: info.littleEndian)
    }

    /// Decodes `count` 16-bit samples starting at `byteOffset` of `data` to Float32 in `[-1, 1)`.
    public static func decodeSamples(_ data: Data, byteOffset: Int = 0, count: Int, littleEndian: Bool) -> [Float] {
        let count = max(0, min(count, (data.count - byteOffset) / bytesPerFrame))
        var out = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for i in 0..<count {
                let v = raw.loadUnaligned(fromByteOffset: byteOffset + i * bytesPerFrame, as: UInt16.self)
                let host = littleEndian ? UInt16(littleEndian: v) : UInt16(bigEndian: v)
                out[i] = Float(Int16(bitPattern: host)) / 32768
            }
        }
        return out
    }

    /// Encodes Float32 samples as little-endian Int16 (clamped, NaN -> 0).
    public static func encode<C: Collection>(_ samples: C) -> Data where C.Element == Float {
        var data = Data(count: samples.count * bytesPerFrame)
        data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            var offset = 0
            for s in samples {
                raw.storeBytes(of: quantize(s).littleEndian, toByteOffset: offset, as: Int16.self)
                offset += bytesPerFrame
            }
        }
        return data
    }

    public static func quantize(_ x: Float) -> Int16 {
        guard x.isFinite else { return 0 }
        let clamped = max(-1, min(1, x))
        return Int16((clamped * 32767).rounded())
    }

    // MARK: - Byte helpers

    static func appendBE(_ d: inout Data, _ v: UInt16) {
        d.append(UInt8(truncatingIfNeeded: v >> 8)); d.append(UInt8(truncatingIfNeeded: v))
    }
    static func appendBE(_ d: inout Data, _ v: UInt32) {
        for shift in stride(from: 24, through: 0, by: -8) { d.append(UInt8(truncatingIfNeeded: v >> UInt32(shift))) }
    }
    static func appendBE(_ d: inout Data, _ v: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) { d.append(UInt8(truncatingIfNeeded: v >> UInt64(shift))) }
    }
    static func byte(_ d: Data, _ i: Int) -> UInt8 { d[d.startIndex + i] }
    static func readBE32(_ d: Data, _ off: Int) -> UInt32 {
        var v: UInt32 = 0
        for i in 0..<4 { v = (v << 8) | UInt32(byte(d, off + i)) }
        return v
    }
    static func readBE64(_ d: Data, _ off: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v = (v << 8) | UInt64(byte(d, off + i)) }
        return v
    }
    static func readTag(_ d: Data, _ off: Int) -> String {
        guard off + 4 <= d.count else { return "" }
        return String(decoding: (0..<4).map { byte(d, off + $0) }, as: UTF8.self)
    }
}

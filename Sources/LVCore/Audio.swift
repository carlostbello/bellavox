import Foundation

/// Canonical inference audio format: 16 kHz, mono, Float32, finite samples.
public enum CanonicalAudio {
    public static let sampleRate: Double = 16_000
    public static let sampleRateInt: Int = 16_000
}

public enum CaptureSourceID: String, Sendable, Codable, CaseIterable, Hashable {
    case microphone
    case systemAudio
}

public enum GapReason: String, Sendable, Codable {
    case deviceChanged
    case interrupted
    case overflow
    case sleep
    case permissionLost
    case unknown
}

/// A known discontinuity on a capture timeline. Timestamps are never stretched over a gap.
public struct TimelineGap: Sendable, Codable, Hashable {
    public let start: HostTime
    public let end: HostTime
    public let reason: GapReason
    public init(start: HostTime, end: HostTime, reason: GapReason) {
        self.start = start
        self.end = max(start, end)
        self.reason = reason
    }
}

/// Half-open host-time interval `[start, end)` that was muted and excised before any consumer.
public struct MuteRange: Sendable, Codable, Hashable {
    public let start: HostTime
    public let end: HostTime
    public init(start: HostTime, end: HostTime) {
        self.start = start
        self.end = max(start, end)
    }
}

/// A block of canonical (16 kHz mono) samples whose first sample was captured at `start`.
public struct PCMChunk: Sendable {
    public let samples: [Float]
    public let start: HostTime
    public let intentionallySilent: Bool
    public init(samples: [Float], start: HostTime, intentionallySilent: Bool = false) {
        self.samples = samples
        self.start = start
        self.intentionallySilent = intentionallySilent
    }
    public var duration: Double { Double(samples.count) / CanonicalAudio.sampleRate }
}

/// A contiguous span of canonical audio handed to inference or retained storage.
/// For dictation this is post-excision: muted samples are already absent, and `muteRanges`
/// records what was removed (metadata only, never samples).
public struct AudioSpan: Sendable {
    public let samples: [Float]
    public let start: HostTime
    public let gaps: [TimelineGap]
    public let muteRanges: [MuteRange]

    public init(samples: [Float], start: HostTime, gaps: [TimelineGap] = [], muteRanges: [MuteRange] = []) {
        self.samples = samples
        self.start = start
        self.gaps = gaps
        self.muteRanges = muteRanges
    }

    public var duration: Double { Double(samples.count) / CanonicalAudio.sampleRate }
    /// For a contiguous span, host time immediately after its last sample.
    public var contiguousEnd: HostTime { start.adding(seconds: duration) }
    public var isEmpty: Bool { samples.isEmpty }
}

public enum CaptureEvent: Sendable {
    case audio(PCMChunk)
    case gap(TimelineGap)
    case deviceChanged
    case failed(CaptureError)
}

public struct SourcedCaptureEvent: Sendable {
    public let source: CaptureSourceID
    public let event: CaptureEvent
    public init(source: CaptureSourceID, event: CaptureEvent) {
        self.source = source
        self.event = event
    }
}

public struct CaptureConfig: Sendable, Equatable {
    /// Audio retained before the press so the first syllable is not clipped.
    public var preRollSeconds: Double
    /// Audio kept after release.
    public var releaseTailSeconds: Double
    /// Hard ceiling on one dictation clip; capture stops and finalizes beyond it.
    public var maxDictationSeconds: Double
    public init(preRollSeconds: Double = 0.4, releaseTailSeconds: Double = 0.2, maxDictationSeconds: Double = 300) {
        self.preRollSeconds = preRollSeconds
        self.releaseTailSeconds = releaseTailSeconds
        self.maxDictationSeconds = maxDictationSeconds
    }
}

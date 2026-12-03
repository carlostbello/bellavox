import Foundation
import LVCore
import os

/// Launch recovery for meetings interrupted while recording (crash, `kill -9`, power loss).
///
/// A meeting is recoverable when its header has no `endedAt`, nobody holds its `active.lock`
/// (an active recording in this or another process is never touched), it has been
/// auto-recovered fewer than `maxAttempts` times, and at least one track has audio. Recovery
/// stamps `endedAt` from the longest track and counts the attempt *before* finalizing, so a
/// meeting whose finalize keeps failing (or crashing) stops being retried automatically after
/// `maxAttempts`; manual Finalize stays available. Raw tracks are never modified.
public struct MeetingRecovery: Sendable {
    public static let maxAttempts = 2

    public init() {}

    /// Interrupted meetings eligible for automatic finalize, oldest first.
    public func recoverableMeetings(in store: any MeetingStoring, excluding activeID: MeetingID? = nil) async -> [MeetingHeader] {
        let headers: [MeetingHeader]
        do {
            headers = try await store.list()
        } catch {
            LVLog.meetings.error("recovery: meeting list unavailable")
            return []
        }
        var result: [MeetingHeader] = []
        for header in headers.sorted(by: { $0.createdAt < $1.createdAt }) {
            guard header.endedAt == nil, header.id != activeID,
                  (header.recoveryAttempts ?? 0) < Self.maxAttempts else { continue }
            if await store.isActiveLockHeld(header.id) { continue }
            if await maxTrackFrames(header, in: store) > 0 { result.append(header) }
        }
        return result
    }

    /// Stamps `endedAt` (meeting start plus the longest track, never after `now`), counts the
    /// recovery attempt, persists the header and returns it.
    public func prepareForFinalize(_ header: MeetingHeader, in store: any MeetingStoring, now: Date = Date()) async throws -> MeetingHeader {
        let frames = await maxTrackFrames(header, in: store)
        let duration = Double(frames) / CanonicalAudio.sampleRate
        var updated = header
        let estimated = header.createdAt.addingTimeInterval(max(0, duration))
        updated.endedAt = min(estimated, max(now, header.createdAt))
        updated.recoveryAttempts = (header.recoveryAttempts ?? 0) + 1
        try await store.updateHeader(updated)
        LVLog.meetings.info("recovery: prepared meeting attempt=\(updated.recoveryAttempts ?? 0, privacy: .public)")
        return updated
    }

    private func maxTrackFrames(_ header: MeetingHeader, in store: any MeetingStoring) async -> Int64 {
        var longest: Int64 = 0
        for source in header.sources {
            let frames = (try? await store.trackFrameCount(header.id, source: source)) ?? 0
            longest = max(longest, frames)
        }
        return longest
    }
}

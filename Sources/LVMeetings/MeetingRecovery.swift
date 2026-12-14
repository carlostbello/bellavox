import Foundation
import LVCore
import os

/// Launch recovery for recordings with audio awaiting their first publication, including a
/// recording stopped on quit. The published transcript is the durable completion record.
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
            guard header.id != activeID, header.pendingFinalization ?? (header.endedAt == nil),
                  (header.recoveryAttempts ?? 0) < Self.maxAttempts else { continue }
            if await store.isActiveLockHeld(header.id) { continue }
            guard (try? await store.hasPublication(header.id)) == false else { continue }
            if await maxTrackFrames(header, in: store) > 0 { result.append(header) }
        }
        return result
    }

    /// The caller holds the meeting lock through preparation and publication. Reload the
    /// candidate after taking the lock, since another process may have finished it first.
    public func prepareForFinalize(_ header: MeetingHeader, in store: any MeetingStoring, now: Date = Date()) async throws -> MeetingHeader {
        var updated = try await store.meetingHeader(header.id)
        let frames = await maxTrackFrames(updated, in: store)
        guard updated.pendingFinalization ?? (updated.endedAt == nil),
              try await !store.hasPublication(header.id), frames > 0,
              (updated.recoveryAttempts ?? 0) < Self.maxAttempts else {
            throw StorageError.ioFailure("meeting no longer pending recovery")
        }
        if updated.endedAt == nil {
            let duration = Double(frames) / CanonicalAudio.sampleRate
            let estimated = updated.createdAt.addingTimeInterval(duration)
            updated.endedAt = min(estimated, max(now, updated.createdAt))
        }
        updated.pendingFinalization = true
        updated.recoveryAttempts = (updated.recoveryAttempts ?? 0) + 1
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

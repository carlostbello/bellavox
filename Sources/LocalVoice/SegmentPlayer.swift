import os
import AVFAudio
import Foundation
import LVCore
import Observation

/// Plays one transcript segment from its track file: seek to the segment start, stop at its end.
@MainActor
@Observable
final class SegmentPlayer {
    private(set) var playingSegmentID: String?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var stopTask: Task<Void, Never>?

    func toggle(segmentID: String, url: URL?, start: Double, end: Double) {
        if playingSegmentID == segmentID {
            stop()
        } else {
            play(segmentID: segmentID, url: url, start: start, end: end)
        }
    }

    func play(segmentID: String, url: URL?, start: Double, end: Double) {
        stop()
        guard let url else { return }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.prepareToPlay()
            player.currentTime = max(0, min(start, player.duration))
            guard player.play() else { return }
            self.player = player
            playingSegmentID = segmentID
            let duration = max(0.1, end - start)
            stopTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(duration))
                guard !Task.isCancelled else { return }
                self?.stop()
            }
        } catch {
            LVLog.meetings.error("segment playback failed")
        }
    }

    func stop() {
        stopTask?.cancel()
        stopTask = nil
        player?.stop()
        player = nil
        playingSegmentID = nil
    }
}


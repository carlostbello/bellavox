import AppKit
import AVFAudio
import LVCore

/// Confines audio objects to an output queue. Opening an output can wait on Bluetooth or HAL.
final class DictationSoundPlayer: DictationFeedback, @unchecked Sendable {
    private struct Playing {
        let player: AVAudioPlayer
        let startJob: JobID?
        let audition: Bool
    }

    private let queue = DispatchQueue(label: "app.localvoice.dictation.sounds", qos: .userInitiated)
    private let resources = Bundle.main.resourceURL?.appendingPathComponent("Sounds", isDirectory: true)
    private let outputDisabled: Bool
    private var enabled = true
    private var set: DictationSoundSet = .classic
    private var lastStop: HostTime?
    private var pendingStarts: Set<JobID> = []
    private var playing: [UUID: Playing] = [:]
    private var auditionID: UUID?
    private var basso: NSSound?

    init() {
        let environment = ProcessInfo.processInfo.environment
        outputDisabled = ["LV_NO_AUDIO", "HEX_NO_AUDIO"].contains {
            DictationSoundSet.outputDisabled(environment[$0])
        } || environment["LV_UI_QA"] != nil
    }

    func configure(enabled: Bool, set: DictationSoundSet) {
        guard !outputDisabled else { return }
        queue.async {
            self.set = set
            guard self.enabled != enabled else { return }
            self.enabled = enabled
            if !enabled {
                self.pendingStarts.removeAll()
                self.fade { !$0.audition }
                self.basso?.stop()
            }
        }
    }

    func play(_ cue: DictationCue, job: JobID?) {
        guard !outputDisabled else { return }
        queue.async { self.playLive(cue, job: job, willPlay: nil) }
    }

    func playCaptureCue(_ cue: DictationCue, job: JobID, provisional: Bool,
                        willPlay: @escaping @Sendable (Range<HostTime>) -> Void) {
        guard !outputDisabled else { return }
        let requested = DispatchTime.now()
        queue.async {
            guard self.enabled else { return }
            if cue == .start { self.endAudition() }
            if provisional {
                self.pendingStarts.insert(job)
                self.queue.asyncAfter(deadline: requested + .milliseconds(40)) {
                    guard self.pendingStarts.remove(job) != nil else { return }
                    self.playLive(cue, job: job, willPlay: willPlay)
                }
            } else {
                self.playLive(cue, job: job, willPlay: willPlay)
            }
        }
    }

    func retractStart(for job: JobID) {
        guard !outputDisabled else { return }
        queue.async {
            self.pendingStarts.remove(job)
            self.fade { $0.startJob == job }
        }
    }

    func audition(_ set: DictationSoundSet) {
        guard !outputDisabled else { return }
        queue.async {
            self.endAudition()
            let id = UUID()
            self.auditionID = id
            let start = DispatchTime.now()
            for (cue, delay) in [(DictationCue.start, 0), (.stop, 1_400), (.done, 2_100)] {
                self.queue.asyncAfter(deadline: start + .milliseconds(delay)) {
                    guard self.auditionID == id else { return }
                    self.playWAV(set.playback(for: cue), audition: true)
                }
            }
        }
    }

    func stopAudition() {
        guard !outputDisabled else { return }
        queue.async { self.endAudition() }
    }

    private func endAudition() {
        auditionID = nil
        fade { $0.audition }
    }

    private func playLive(_ cue: DictationCue, job: JobID?,
                          willPlay: (@Sendable (Range<HostTime>) -> Void)?) {
        guard enabled else { return }
        let now = HostTime.now()
        if cue == .stop { lastStop = now }
        if cue == .done, let lastStop, now.seconds(since: lastStop) < 2 { return }
        let playback = set.playback(for: cue)
        if playback == .basso {
            if basso == nil { basso = NSSound(named: "Basso") }
            basso?.volume = 0.5
            basso?.stop()
            basso?.play()
        } else {
            playWAV(playback, startJob: cue == .start ? job : nil, willPlay: willPlay)
        }
    }

    private func playWAV(_ playback: DictationSoundSet.Playback, startJob: JobID? = nil, audition: Bool = false,
                         willPlay: (@Sendable (Range<HostTime>) -> Void)? = nil) {
        guard case .wav(let set, let cue) = playback, let resources,
              let player = try? AVAudioPlayer(contentsOf: resources
                .appendingPathComponent(set.rawValue, isDirectory: true)
                .appendingPathComponent(cue.rawValue).appendingPathExtension("wav")) else { return }
        player.volume = 0.5
        guard player.prepareToPlay() else { return }

        if let willPlay {
            let now = HostTime.now()
            let duration = cue == .stop ? stopAudibleDuration(set) : player.duration
            willPlay(now..<now.adding(seconds: duration + 0.060))
        }
        guard player.play() else { return }
        let id = UUID()
        playing[id] = Playing(player: player, startJob: startJob, audition: audition)
        queue.asyncAfter(deadline: .now() + player.duration + 0.5) { self.playing[id] = nil }
    }

    /// Last 10 ms window over -40 dBFS in each bundled stop WAV, as in Hex's audible.rs.
    private func stopAudibleDuration(_ set: DictationSoundSet) -> Double {
        switch set {
        case .classic: 0.100
        case .signature, .soft, .wood: 0.210
        case .click: 0.060
        case .riseAndFall: 0.200
        case .analog: 0.230
        case .thock: 0.050
        }
    }

    private func fade(_ matches: (Playing) -> Bool) {
        let ids = playing.keys.filter { id in playing[id].map(matches) ?? false }
        for id in ids { playing[id]?.player.setVolume(0, fadeDuration: 0.020) }
        queue.asyncAfter(deadline: .now() + .milliseconds(20)) {
            for id in ids {
                self.playing.removeValue(forKey: id)?.player.stop()
            }
        }
    }
}

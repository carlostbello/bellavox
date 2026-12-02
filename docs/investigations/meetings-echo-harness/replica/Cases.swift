import Foundation

// Synthetic two-track meeting cases shared by the replica runner and the production-path test.
// Pure Foundation; no Local Voice types. 16 kHz mono. Signals are noise carriers shaped by a
// syllable-rate envelope (same generator family as the earlier replica and LV's own tests).

enum Syn {
    static let rate = 16_000

    static func noise(_ n: Int, _ seed: UInt64) -> [Float] {
        var s = seed
        return (0..<n).map { _ in
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int64(bitPattern: s >> 11) % 2_000_001) / 1_000_000 - 1
        }
    }

    static func speech(_ secs: Double, _ bursts: [ClosedRange<Double>], amp: Float, hz: Double = 4, seed: UInt64) -> [Float] {
        let n = Int(secs * Double(rate)); let c = noise(n, seed); var o = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / Double(rate)
            guard bursts.contains(where: { $0.contains(t) }) else { continue }
            let e = Float(cos(Double.pi * hz * t)); o[i] = amp * (0.05 + 0.95 * e * e) * c[i]
        }
        return o
    }

    /// Acoustic path: delay (samples), gain, and a 10 ms feedback comb as crude room reverb.
    static func bleed(_ s: [Float], delay: Int, gain: Float, comb: Float = 0.3) -> [Float] {
        var o = [Float](repeating: 0, count: s.count)
        for i in 0..<s.count {
            var y: Float = i - delay >= 0 && i - delay < s.count ? gain * s[i - delay] : 0
            if i >= 160 { y += comb * o[i - 160] }
            o[i] = y
        }
        return o
    }

    static func shift(_ s: [Float], by samples: Int) -> [Float] {
        var o = [Float](repeating: 0, count: s.count)
        for i in 0..<s.count where i - samples >= 0 && i - samples < s.count { o[i] = s[i - samples] }
        return o
    }

    static func add(_ a: [Float], _ b: [Float]) -> [Float] { zip(a, b).map { $0 + $1 } }
    static func room(_ n: Int) -> [Float] { noise(n, 99).map { $0 * 0.001 } }
}

enum Truth: String { case local, bleed, mixed, notSpeech, duplicateOnSystem }

/// A transcript line as an ASR would plausibly produce it (hypothetical text; timings exact).
struct Utt {
    let start: Double
    let end: Double
    let text: String
    let truth: Truth
}

struct SynCase {
    let id: String
    let title: String
    let mic: [Float]
    let sys: [Float]
    let micUtts: [Utt]
    let sysUtts: [Utt]
}

enum Cases {
    static let remoteText = [
        "the quarterly numbers came in higher than forecast",
        "marketing wants another review before launch",
        "please send the slides to everyone today",
        "we should decide on pricing next week",
    ]

    static func all() -> [SynCase] {
        var out: [SynCase] = []
        let T = 30.0, N = Int(T) * Syn.rate
        let bursts: [ClosedRange<Double>] = [2...8, 12...18, 22...28]
        let remote = Syn.speech(T, bursts, amp: 0.3, seed: 1)
        let sysUtts = zip(bursts, remoteText).map { Utt(start: $0.lowerBound, end: $0.upperBound, text: $1, truth: .local) }
        func echoUtts(lag: Double) -> [Utt] {
            zip(bursts, remoteText).map { Utt(start: $0.lowerBound + lag, end: min(T, $0.upperBound + lag), text: $1, truth: .bleed) }
        }

        // 0 baseline: pure bleed, speakers -10 dB, 80 ms acoustic delay
        do {
            let mic = Syn.add(Syn.bleed(remote, delay: 1280, gain: 0.3), Syn.room(N))
            out.append(SynCase(id: "B0", title: "baseline pure bleed (speakers, 80 ms)", mic: mic, sys: remote, micUtts: echoUtts(lag: 0.08), sysUtts: sysUtts))
        }
        // 1 quiet double-talk: local ~5 dB under the bleed, speaking over the remote 14-16 s
        do {
            let local = Syn.speech(T, [14...16], amp: 0.05, hz: 3.3, seed: 7)
            let mic = Syn.add(Syn.add(Syn.bleed(remote, delay: 1280, gain: 0.3), local), Syn.room(N))
            var m = echoUtts(lag: 0.08).filter { $0.start > 20 || $0.start < 10 }
            m.append(Utt(start: 12.08, end: 13.9, text: "marketing wants another review", truth: .bleed))
            m.append(Utt(start: 14.0, end: 16.0, text: "can we push that to friday instead", truth: .local))
            m.append(Utt(start: 16.1, end: 18.08, text: "before launch", truth: .bleed))
            out.append(SynCase(id: "C1", title: "quiet double-talk (local ~5 dB under bleed)", mic: mic, sys: remote, micUtts: m.sorted { $0.start < $1.start }, sysUtts: sysUtts))
        }
        // 2 80 ms interjection inside a bleed sentence (one ASR segment 14.5-16 containing both)
        do {
            let local = Syn.speech(T, [15...15.08], amp: 0.3, hz: 3.3, seed: 7)
            let mic = Syn.add(Syn.add(Syn.bleed(remote, delay: 1280, gain: 0.3), local), Syn.room(N))
            var m = echoUtts(lag: 0.08).filter { $0.start > 20 || $0.start < 10 }
            m.append(Utt(start: 12.08, end: 14.4, text: "marketing wants another", truth: .bleed))
            m.append(Utt(start: 14.5, end: 16.0, text: "review no before", truth: .mixed))
            m.append(Utt(start: 16.1, end: 18.08, text: "launch", truth: .bleed))
            out.append(SynCase(id: "C2", title: "80 ms interjection inside a bleed segment", mic: mic, sys: remote, micUtts: m.sorted { $0.start < $1.start }, sysUtts: sysUtts))
        }
        // 3 system track stamped late vs mic (mic leads by 400 ms -> lag -20 frames, outside -15)
        for (lateMs, id) in [(200, "C3a"), (400, "C3b")] {
            let sysLate = Syn.shift(remote, by: lateMs * 16)
            let mic = Syn.add(Syn.bleed(remote, delay: 0, gain: 0.3), Syn.room(N))
            let su = sysUtts.map { Utt(start: $0.start + Double(lateMs) / 1000, end: $0.end + Double(lateMs) / 1000, text: $0.text, truth: $0.truth) }
            out.append(SynCase(id: id, title: "system track \(lateMs) ms behind mic", mic: mic, sys: sysLate, micUtts: echoUtts(lag: 0), sysUtts: su))
        }
        // 7 large output latency (e.g. Bluetooth speaker): mic lags system by 700 / 1000 ms (> +600)
        for (ms, id) in [(700, "C7a"), (1000, "C7b")] {
            let mic = Syn.add(Syn.bleed(remote, delay: ms * 16, gain: 0.3), Syn.room(N))
            out.append(SynCase(id: id, title: "mic lags system by \(ms) ms (BT-like latency)", mic: mic, sys: remote, micUtts: echoUtts(lag: Double(ms) / 1000), sysUtts: sysUtts))
        }
        // 5 far end plays your own voice back (remote side without AEC), 250 ms later on the system track
        do {
            let local = Syn.speech(T, [9...11], amp: 0.2, seed: 7)
            let sys = Syn.add(remote, Syn.bleed(local, delay: 4000, gain: 0.5, comb: 0))
            let mic = Syn.add(Syn.add(Syn.bleed(sys, delay: 1280, gain: 0.3), local), Syn.room(N))
            var m = echoUtts(lag: 0.08)
            m.append(Utt(start: 9, end: 11, text: "i think the forecast was too optimistic", truth: .local))
            var s = sysUtts
            s.append(Utt(start: 9.25, end: 11.25, text: "i think the forecast was too optimistic", truth: .duplicateOnSystem))
            out.append(SynCase(id: "C5", title: "far end echoes your voice back on the system track", mic: mic, sys: sys, micUtts: m.sorted { $0.start < $1.start }, sysUtts: s.sorted { $0.start < $1.start }))
        }
        // 6 howl / feedback: 1 kHz tone in the mic only, 15-17 s, on top of bleed (ASR may emit junk)
        do {
            var mic = Syn.add(Syn.bleed(remote, delay: 1280, gain: 0.3), Syn.room(N))
            for i in 15 * Syn.rate..<17 * Syn.rate { mic[i] += 0.5 * Float(sin(2 * Double.pi * 1000 * Double(i) / 16_000)) }
            var m = echoUtts(lag: 0.08).filter { $0.start > 20 || $0.start < 10 }
            m.append(Utt(start: 12.08, end: 14.9, text: "marketing wants another review", truth: .bleed))
            m.append(Utt(start: 15.0, end: 17.0, text: "ooh", truth: .notSpeech))
            out.append(SynCase(id: "C6", title: "howl tone in mic (feedback-like)", mic: mic, sys: remote, micUtts: m.sorted { $0.start < $1.start }, sysUtts: sysUtts))
        }
        // 8 long unpunctuated mic segment: 1.5 s of local speech inside 6 s of bleed (one segment)
        do {
            let local = Syn.speech(T, [14...15.5], amp: 0.3, hz: 3.3, seed: 7)
            let mic = Syn.add(Syn.add(Syn.bleed(remote, delay: 1280, gain: 0.3), local), Syn.room(N))
            var m = echoUtts(lag: 0.08).filter { $0.start > 20 || $0.start < 10 }
            m.append(Utt(start: 12.08, end: 18.08, text: "marketing wants another review sorry go ahead before launch", truth: .mixed))
            out.append(SynCase(id: "C8", title: "1.5 s local inside a 6 s bleed segment (no sentence break)", mic: mic, sys: remote, micUtts: m.sorted { $0.start < $1.start }, sysUtts: sysUtts))
        }
        // 9 short backchannel ("yeah", 300 ms) at the bleed level while the far end talks, own segment
        do {
            let local = Syn.speech(T, [15...15.3], amp: 0.09, hz: 3.3, seed: 7)
            let mic = Syn.add(Syn.add(Syn.bleed(remote, delay: 1280, gain: 0.3), local), Syn.room(N))
            var m = echoUtts(lag: 0.08).filter { $0.start > 20 || $0.start < 10 }
            m.append(Utt(start: 12.08, end: 14.6, text: "marketing wants another review", truth: .bleed))
            m.append(Utt(start: 15.0, end: 15.3, text: "yeah", truth: .local))
            m.append(Utt(start: 16.9, end: 18.08, text: "before launch", truth: .bleed))
            out.append(SynCase(id: "C9", title: "300 ms backchannel at bleed level during remote speech", mic: mic, sys: remote, micUtts: m.sorted { $0.start < $1.start }, sysUtts: sysUtts))
        }
        // 10 global tap: music from another app on the system track, quiet local speech over it
        do {
            let music = Syn.speech(T, [0...30], amp: 0.2, hz: 1.7, seed: 11)
            let local = Syn.speech(T, [9...11], amp: 0.1, seed: 7)
            let mic = Syn.add(Syn.add(Syn.bleed(music, delay: 1280, gain: 0.3), local), Syn.room(N))
            let m = [Utt(start: 9, end: 11, text: "let me share my screen", truth: .local)]
            out.append(SynCase(id: "C10", title: "other-app music on global tap; quiet local speech", mic: mic, sys: music, micUtts: m, sysUtts: []))
        }
        // 11 echo repeats words: the user repeats the far end's phrase (local, same words) 1 s later
        do {
            let local = Syn.speech(T, [18.5...20.5], amp: 0.3, hz: 3.3, seed: 7)
            let mic = Syn.add(Syn.add(Syn.bleed(remote, delay: 1280, gain: 0.3), local), Syn.room(N))
            var m = echoUtts(lag: 0.08)
            m.append(Utt(start: 18.5, end: 20.5, text: "marketing wants another review before launch", truth: .local))
            out.append(SynCase(id: "C11", title: "you repeat the far end's sentence 0.5 s after it ends", mic: mic, sys: remote, micUtts: m.sorted { $0.start < $1.start }, sysUtts: sysUtts))
        }
        // Long mute cases (120 s): bleed every 6 s, mic zeroed for a span
        let T2 = 120.0, N2 = Int(T2) * Syn.rate
        let bursts2 = stride(from: 2.0, to: 118.0, by: 6.0).map { $0...($0 + 4) }
        let remote2 = Syn.speech(T2, bursts2, amp: 0.3, seed: 1)
        let words2 = ["alpha bravo charlie delta echo", "foxtrot golf hotel india juliet", "kilo lima mike november oscar"]
        for (muteSecs, muteStart, id) in [(10.0, 50.0, "C4a"), (30.0, 40.0, "C4b"), (60.0, 30.0, "C4c")] {
            var mic = Syn.add(Syn.bleed(remote2, delay: 1280, gain: 0.3), Syn.room(N2))
            for i in Int(muteStart * 16_000)..<Int((muteStart + muteSecs) * 16_000) { mic[i] = 0 }
            let muted = muteStart...(muteStart + muteSecs)
            let m = bursts2.enumerated().compactMap { (k, b) -> Utt? in
                let s = b.lowerBound + 0.08, e = b.upperBound + 0.08
                if muted.contains(s) || muted.contains(e) { return nil } // ASR hears nothing while muted
                return Utt(start: s, end: e, text: words2[k % 3], truth: .bleed)
            }
            let su = bursts2.enumerated().map { Utt(start: $1.lowerBound, end: $1.upperBound, text: words2[$0 % 3], truth: .local) }
            out.append(SynCase(id: id, title: "mic muted \(Int(muteSecs)) s of 120 s (at \(Int(muteStart)) s)", mic: mic, sys: remote2, micUtts: m, sysUtts: su))
        }
        return out
    }
}

import Foundation

// RE-IMPLEMENTATIONS written from reading upstream sources; not copied code.
//  - HexEcho: anomalyco/hex@82d4223 src/meeting/echo.rs (signal layer) + transcript.rs
//    suppress_microphone_utterances (transcript layer). MIT upstream.
//  - FluidText: altic-dev/FluidVoice@69dd1b1 MeetingTextOverlapEchoVerdictProvider +
//    MeetingEchoDetector thresholds (GPL upstream: only the published thresholds/rules are
//    re-expressed here; the stopword list is our own approximation).

enum HexSignal: String { case local = "Local", bleed = "Bleed", none = "None" }

struct HexEcho {
    let mic: [Float]   // dB per 20 ms frame
    let sys: [Float]
    static let silent: Float = -100

    init(mic: [Float], sys: [Float], rate: Int = 16_000) {
        self.mic = HexEcho.frames(mic, rate)
        self.sys = HexEcho.frames(sys, rate)
    }

    static func frames(_ x: [Float], _ rate: Int) -> [Float] {
        let n = rate / 50
        return stride(from: 0, to: x.count, by: n).map { i in
            let s = x[i..<min(x.count, i + n)]
            let ms = s.reduce(0) { $0 + Double($1 * $1) } / Double(s.count)
            return Float(10 * log10(ms + 1e-10))
        }
    }

    func at(_ a: [Float], _ f: Int) -> Float { f >= 0 && f < a.count ? a[f] : HexEcho.silent }

    static func pct(_ v: [Float], _ p: Float) -> Float? {
        guard !v.isEmpty else { return nil }
        let s = v.sorted(); return s[Int((Float(s.count - 1) * p).rounded())]
    }

    static func pearson(_ pairs: [(Float, Float)]) -> Float {
        let c = Float(pairs.count)
        let mx = pairs.reduce(0) { $0 + $1.0 / c }, my = pairs.reduce(0) { $0 + $1.1 / c }
        var cov: Float = 0, vx: Float = 0, vy: Float = 0
        for (x, y) in pairs { cov += (x - mx) * (y - my); vx += (x - mx) * (x - mx); vy += (y - my) * (y - my) }
        let d = (vx * vy).squareRoot()
        return d <= .ulpOfOne ? 0 : cov / d
    }

    /// Best (correlation, lag) for the 10 s block containing the span centre, over ±60 s.
    func coupling(_ first: Int, _ last: Int) -> (Float, Int)? {
        let block = (first + last) / 2 / 500
        let center = block * 500 + 250
        let start = max(0, center - 3000), end = min(center + 3000, mic.count)
        var best: (Float, Int)?
        for lag in -15...30 {
            var pairs: [(Float, Float)] = []
            if start < end {
                for f in start..<end { let s = at(sys, f - lag); if s > -55 { pairs.append((at(mic, f), s)) } }
            }
            guard pairs.count >= 25 else { continue }
            let r = HexEcho.pearson(pairs)
            if best == nil || r > best!.0 { best = (r, lag) }
        }
        return best
    }

    struct Locality { let share: Float; let burst: Int }

    func locality(_ startS: Double, _ endS: Double) -> Locality? {
        let first = Int(startS * 50), last = max(Int(endS * 50), first + 1)
        let cStart = max(0, Int((startS - 5) * 50)), cEnd = max(min(Int((endS + 5) * 50), mic.count), last)
        guard let floor = HexEcho.pct((cStart..<cEnd).map { at(mic, $0) }, 0.1) else { return nil }
        let active = (first..<last).filter { at(mic, $0) >= floor + 6 }
        guard let (corr, lag) = coupling(first, last), corr >= 0.2 else {
            return active.count >= 10 ? Locality(share: 1, burst: min(active.count, 50)) : nil
        }
        func remoteAt(_ f: Int) -> Float {
            let src = f - lag
            var v = HexEcho.silent
            for r in 0...8 { v = max(v, at(sys, src - r) - Float(r) * 1.5) }
            return max(v, at(sys, src + 1) - 1.5)
        }
        func spanGain(_ r: Range<Int>, _ minFrames: Int) -> Float? {
            guard r.lowerBound < r.upperBound else { return nil }
            let loud = r.map { at(sys, $0 - lag) }.filter { $0 > -55 }
            guard loud.count >= minFrames, let thr = HexEcho.pct(loud, 0.5) else { return nil }
            return HexEcho.pct(r.filter { at(sys, $0 - lag) >= thr }.map { at(mic, $0) - remoteAt($0) }, 0.35)
        }
        let sides = [spanGain(cStart..<first, 10), spanGain(last..<cEnd, 10)].compactMap { $0 }
        guard let gain = sides.max() ?? spanGain(cStart..<cEnd, 1) else { return nil }
        let local = active.filter { at(mic, $0) > max(gain + remoteAt($0), floor) + 9 }
        if active.count < 10 {
            let remoteFrames = (first..<last).filter { remoteAt($0) > -55 }.count
            if local.isEmpty && remoteFrames * 2 >= last - first { return Locality(share: 0, burst: 0) }
            return nil
        }
        var burst = 0, from = 0
        for (to, f) in local.enumerated() {
            while local[from] <= f - 50 { from += 1 }
            burst = max(burst, to + 1 - from)
        }
        return Locality(share: Float(local.count) / Float(active.count), burst: burst)
    }

    func assess(_ s: Double, _ e: Double) -> HexSignal {
        guard let l = locality(s, e) else { return .none }
        if l.share >= 0.5 { return .local }
        if l.share <= 0.2 && l.burst < 25 { return .bleed }
        return .none
    }

    // --- transcript layer ---
    static func tokens(_ t: String) -> [String] {
        t.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
    static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        var prev = Array(0...b.count), cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...max(1, a.count) where !a.isEmpty {
            cur[0] = i
            for j in 1...max(1, b.count) where !b.isEmpty {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return a.isEmpty ? b.count : (b.isEmpty ? a.count : prev[b.count])
    }
    static func tokensMatch(_ l: String, _ r: String) -> Bool {
        if l == r { return true }
        let a = Array(l), b = Array(r)
        guard a.count >= 3, b.count >= 3 else { return false }
        return 1 - Float(editDistance(a, b)) / Float(max(a.count, b.count)) >= 0.6
    }
    static func echoScore(_ spoken: [String], _ s: Double, _ e: Double, _ remote: [Utt]) -> Float {
        guard !spoken.isEmpty else { return 0 }
        let lo = s - 1.5, hi = e + 1.5
        let slice = remote.filter { $0.start < hi && $0.end > lo }
        guard !slice.isEmpty else { return 0 }
        let m = spoken.filter { t in slice.contains { tokens($0.text).contains { tokensMatch(t, $0) } } }.count
        return Float(m) / Float(spoken.count)
    }

    /// Returns a drop flag per mic entry (entries sorted by start).
    func suppress(_ entries: [Utt], system: [Utt]) -> [Bool] {
        var dropped = [Bool](repeating: false, count: entries.count)
        var groups: [[Int]] = []
        for (i, e) in entries.enumerated() {
            if let g = groups.last, e.start - entries[g.last!].end <= 0.7 { groups[groups.count - 1].append(i) } else { groups.append([i]) }
        }
        func isEcho(_ spoken: [String], _ s: Double, _ e: Double, _ judge: Bool) -> Bool {
            switch assess(s, e) {
            case .bleed: return true
            case .local: return false
            case .none: return judge && HexEcho.echoScore(spoken, s, e, system) >= 0.6
            }
        }
        for g in groups {
            let spoken = g.flatMap { HexEcho.tokens(entries[$0].text) }
            let end = g.map { entries[$0].end }.max()!
            if isEcho(spoken, entries[g[0]].start, end, true) {
                for i in g {
                    dropped[i] = HexEcho.tokens(entries[i].text).count < 3 || assess(entries[i].start, entries[i].end) != .local
                }
                continue
            }
            if g.count == 1 { continue }
            for i in g {
                let sp = HexEcho.tokens(entries[i].text)
                if isEcho(sp, entries[i].start, entries[i].end, sp.count >= 3) { dropped[i] = true }
            }
        }
        return dropped
    }
}

/// FluidVoice-style text-only echo verdict per mic word (AEC3 NOT simulated).
enum FluidText {
    // Our own approximation of a ~30-word stopword set.
    static let stop: Set<String> = ["the", "a", "an", "and", "or", "but", "so", "to", "of", "in", "on", "it", "is", "was",
                                    "i", "you", "we", "they", "that", "this", "like", "just", "know", "yeah", "ok", "okay",
                                    "right", "mean", "my", "me"]
    static func words(_ t: String) -> [String] { HexEcho.tokens(t) }
    static func content(_ t: String) -> Set<String> { Set(words(t).filter { !stop.contains($0) }) }
    static func likelyEcho(_ mic: String, _ remote: String) -> Bool {
        guard words(mic).count >= 4 else { return false }
        let cm = content(mic), cr = content(remote)
        let shared = cm.intersection(cr).count
        guard shared >= 2, !cm.isEmpty, !cr.isEmpty else { return false }
        let score = Double(shared) / Double(cm.count)
        return cm.count < 4 ? score >= 1 : score >= 0.5
    }

    struct Word { let text: String; let start: Double; let end: Double; let utt: Int }

    static func explode(_ utts: [Utt]) -> [Word] {
        utts.enumerated().flatMap { (k, u) -> [Word] in
            let w = words(u.text); let d = (u.end - u.start) / Double(max(1, w.count))
            return w.enumerated().map { Word(text: $1, start: u.start + Double($0) * d, end: u.start + Double($0 + 1) * d, utt: k) }
        }
    }

    /// Fraction of words dropped per mic utterance.
    static func droppedFraction(mic: [Utt], app: [Utt]) -> [Double] {
        let mw = explode(mic), aw = explode(app)
        var dropped = [Int](repeating: 0, count: mic.count), total = [Int](repeating: 0, count: mic.count)
        for w in mw {
            total[w.utt] += 1
            let lo = max(0, w.start - 2), hi = w.end + 2
            let ctxMic = mw.filter { min($0.end, hi) - max($0.start, lo) > 0 }
            let ctxApp = aw.filter { min($0.end, hi) - max($0.start, lo) > 0 }
            let causal = Set(ctxApp.filter { $0.start <= w.end }.map(\.text))
            if likelyEcho(ctxMic.map(\.text).joined(separator: " "), ctxApp.map(\.text).joined(separator: " ")), causal.contains(w.text) {
                dropped[w.utt] += 1
            }
        }
        return zip(dropped, total).map { $1 == 0 ? 0 : Double($0) / Double($1) }
    }
}

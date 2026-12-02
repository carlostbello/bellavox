import Foundation
enum VariantFlags { nonisolated(unsafe) static var skipSilentMic = false; nonisolated(unsafe) static var shareRule = false }
let configs: [(String, Bool, Bool)] = [("LV as shipped", false, false), ("V1 skip silent mic in coupling", true, false), ("V2 share/burst rule", false, true), ("V3 both", true, true)]
var table: [String: [String]] = [:]
let cases = Cases.all()
for (name, s, r) in configs {
    VariantFlags.skipSilentMic = s; VariantFlags.shareRule = r
    for c in cases {
        let a = EchoBleedAnalysis(microphone: .compute(samples: c.mic), system: .compute(samples: c.sys))
        var wrong: [String] = []
        for u in c.micUtts {
            let drop = a.classify(start: u.start, end: u.end).isBleed
            let ok: Bool
            switch u.truth { case .bleed: ok = drop; case .local: ok = !drop; case .notSpeech: ok = drop; case .mixed: ok = true; case .duplicateOnSystem: ok = true }
            if !ok { wrong.append("\(u.truth.rawValue)@\(Int(u.start))->\(drop ? "DROP" : "keep")") }
            if u.truth == .mixed { wrong.append("(mixed@\(Int(u.start))->\(drop ? "DROP" : "keep"))") }
        }
        table[c.id, default: []].append("\(name): \(wrong.isEmpty ? "all correct" : wrong.joined(separator: " "))")
    }
}
for c in cases { print("== \(c.id) \(c.title)"); for l in table[c.id]! { print("   " + l) } }

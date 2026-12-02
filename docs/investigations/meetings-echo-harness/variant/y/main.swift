import Foundation
enum VariantFlags { nonisolated(unsafe) static var skipSilentMic = true; nonisolated(unsafe) static var shareRule = false }
// Sub-segment idea: classify ~word-sized windows (0.5 s) with the SHIPPED keep rule (>=5 local
// frames), mute-aware coupling on. Report which windows would be dropped.
for c in Cases.all() where ["C3b", "C7b", "C8", "C1", "C9", "C4c", "C5", "C11"].contains(c.id) {
  let a = EchoBleedAnalysis(microphone: .compute(samples: c.mic), system: .compute(samples: c.sys))
  var line = "\(c.id):"
  for u in c.micUtts {
    var s = u.start; var marks = ""
    while s < u.end - 1e-6 { let e = min(u.end, s + 0.5); marks += a.classify(start: s, end: e).isBleed ? "x" : "K"; s = e }
    line += " [\(Int(u.start))s \(u.truth.rawValue) \(marks)]"
  }
  print(line)
}

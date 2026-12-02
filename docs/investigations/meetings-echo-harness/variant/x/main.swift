import Foundation
enum VariantFlags { nonisolated(unsafe) static var skipSilentMic = false; nonisolated(unsafe) static var shareRule = false }
let T = 30.0, N = Int(T) * Syn.rate
let remote = Syn.speech(T, [2...8, 12...18, 22...28], amp: 0.3, seed: 1)
for dur in [0.2, 0.4, 0.6, 1.0] {
  let local = Syn.speech(T, [15...(15 + dur)], amp: 0.3, hz: 3.3, seed: 7)
  let mic = Syn.add(Syn.add(Syn.bleed(remote, delay: 1280, gain: 0.3), local), Syn.room(N))
  var out = "local \(dur)s inside one 6 s mic segment (12.08-18.08):"
  for (name, r) in [("shipped", false), ("shareRule", true)] {
    VariantFlags.shareRule = r
    let a = EchoBleedAnalysis(microphone: .compute(samples: mic), system: .compute(samples: remote))
    let d = a.classify(start: 12.08, end: 18.08)
    out += " \(name)=\(d.isBleed ? "DROP" : "keep")(loc=\(d.localFrames)/act=\(d.activeFrames))"
  }
  print(out)
}

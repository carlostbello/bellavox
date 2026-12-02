import Foundation

// REPLICA runner: Local Voice classifier (byte-identical copy of aa31d1f EchoBleedClassifier.swift)
// applied per mic segment like SegmentBuilder.suppressingBleed, next to the Hex and FluidVoice
// re-implementations. Output: one line per mic utterance.

func fmt(_ x: Double) -> String { String(format: "%5.2f", x) }

for c in Cases.all() {
    print("=== \(c.id): \(c.title)")
    let lvA = EchoBleedAnalysis(microphone: .compute(samples: c.mic), system: .compute(samples: c.sys))
    let hex = HexEcho(mic: c.mic, sys: c.sys)
    let hexDrop = hex.suppress(c.micUtts, system: c.sysUtts)
    let fluid = FluidText.droppedFraction(mic: c.micUtts, app: c.sysUtts)
    for (k, u) in c.micUtts.enumerated() {
        let d = lvA.classify(start: u.start, end: u.end)
        let lv = d.isBleed ? "DROP" : "keep"
        let hs = hex.assess(u.start, u.end)
        let loc = hex.locality(u.start, u.end)
        let hexStr = (hexDrop[k] ? "DROP" : "keep") + "(\(hs.rawValue)" + (loc.map { String(format: " sh=%.2f b=%d", $0.share, $0.burst) } ?? "") + ")"
        let fl = fluid[k] == 0 ? "keep" : String(format: "DROP %.0f%% words", fluid[k] * 100)
        print("  [\(fmt(u.start))-\(fmt(u.end))] truth=\(u.truth.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0)) LV=\(lv)(\(d.reason.rawValue) lag=\(d.lagFrames) coup=\(String(format: "%.2f", d.coupling)) act=\(d.activeFrames) loc=\(d.localFrames))  HEX=\(hexStr)  FLUIDtext=\(fl)  \"\(u.text)\"")
    }
    let dupSys = c.sysUtts.filter { $0.truth == .duplicateOnSystem }
    for u in dupSys { print("  SYSTEM duplicate [\(fmt(u.start))-\(fmt(u.end))] \"\(u.text)\": no app filters system lines -> survives in LV, Hex, FluidVoice") }
}

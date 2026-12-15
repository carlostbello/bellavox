import Testing
@testable import LVMeetings

struct ReferenceReductionTests {
    @Test func uncertainInputsRemainUnchanged() {
        let reference = BleedMeeting.speech(0...5, amplitude: 0.3, syllableHz: 4, seed: 32)
        let local = BleedMeeting.speech(0...5, amplitude: 0.05, syllableHz: 4, seed: 222)
        #expect(!EchoSuppression().parameters.reduceReference)
        #expect(ReferenceReduction.reduce(local, reference: reference) == local)
        #expect(ReferenceReduction.reduce(local, reference: []) == local)
        #expect(ReferenceReduction.reduce(reference, reference: reference) == reference)
        var mixed = local
        for i in 2000..<3000 { mixed[i] = reference[i] * 0.15 }
        #expect(ReferenceReduction.reduce(mixed, reference: reference) == mixed)
    }

    @Test(arguments: [-1301, 756, 14101])
    func protectsGapsAndIndependentSpeech(at lag: Int) {
        let ref = BleedMeeting.speech(0...5, amplitude: 0.3, syllableHz: 4, seed: 52)
        let local = BleedMeeting.speech(2.5...3, amplitude: 0.02, syllableHz: 6, seed: 9)
        var mic = local
        for i in mic.indices where ref.indices.contains(i - lag) {
            mic[i] += ref[i - lag] * 0.2
        }
        for i in 20000..<26000 { mic[i] = 0 }
        let output = ReferenceReduction.reduce(mic, reference: ref)
        #expect(output[20000..<26000].allSatisfy { $0 == 0 })
        let error = zip(output, local).reduce(0.0) { $0 + Double(abs($1.0 - $1.1)) }
        #expect(error < 0.01)
    }
}

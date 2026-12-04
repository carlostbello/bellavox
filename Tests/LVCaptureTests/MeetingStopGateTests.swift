import LVCore
import Testing
@testable import LVCapture

@Suite struct MeetingStopGateTests {
    @Test func onlyTheFirstStopOwnsTheRecordingAndAFinishedOneIsNeverStoppedAgain() {
        var gate = MeetingStopGate()
        let rec = MeetingID()
        let first = gate.begin(rec)
        let racing = gate.begin(rec) // e.g. Stop clicked while quitting, or source loss
        #expect(first && !racing)
        #expect(gate.inFlight == rec)
        gate.end(rec)
        let again = gate.begin(rec)
        #expect(!again, "a finished recording is never stopped/finalized twice")
        #expect(gate.inFlight == nil)
    }

    @Test func aFailedStopCanBeRetriedAndOtherRecordingsAreIndependent() {
        var gate = MeetingStopGate()
        let a = MeetingID(), b = MeetingID()
        _ = gate.begin(a)
        gate.abandon(a) // session stop threw before taking effect
        let retry = gate.begin(a)
        #expect(retry)
        gate.end(a)
        let other = gate.begin(b)
        #expect(other)
    }
}

import LVCore
import Testing
@testable import LVCapture

/// Hex src/meeting/speakers/watch/tests.rs: require a sustained remote holder.
@Suite struct RemoteFloorTrackerTests {
    @Test func revealsOnlyConfirmedSwitchesAndUsesTheFirstObservationTime() {
        var tracker = RemoteFloorTracker()
        let origin = HostTime(nanos: 10_000_000_000)
        func time(_ seconds: Double) -> HostTime { origin.adding(seconds: seconds) }

        #expect(tracker.observe("a", at: time(0)) == nil)
        #expect(tracker.observe("a", at: time(0.8)) == nil)
        #expect(tracker.observe("b", at: time(2)) == nil)
        #expect(tracker.observe(nil, at: time(2.5)) == nil)
        #expect(tracker.observe("b", at: time(3)) == nil)
        #expect(tracker.observe("b", at: time(5.5)) == nil)
        #expect(tracker.observe("b", at: time(6.3)) == time(5.5))
        #expect(tracker.observe("b", at: time(7)) == nil)
    }
}

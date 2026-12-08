import LVCore
import Testing
@testable import LVCapture

@Suite struct EngineRebuildBudgetTests {
    private func at(_ seconds: Double) -> HostTime { HostTime(nanos: UInt64(seconds * 1_000_000_000)) }

    @Test func stopsARestartLoopButRecoversAfterTheWindow() {
        var budget = EngineRebuildBudget()
        var allowed: [Bool] = []
        for i in 0..<EngineRebuildBudget.limit { allowed.append(budget.allow(at: at(10 + Double(i) * 0.2))) }
        #expect(allowed.allSatisfy { $0 })
        let fifth = budget.allow(at: at(11))   // a fifth rebuild inside 5 s is a loop
        #expect(!fifth)
        let later = budget.allow(at: at(17))   // a later, genuine device change still rebuilds
        #expect(later)
    }

    @Test func spacedChangesNeverTripTheBudget() {
        var budget = EngineRebuildBudget()
        var allowed: [Bool] = []
        for i in 0..<20 { allowed.append(budget.allow(at: at(Double(i) * 2))) }
        #expect(allowed.allSatisfy { $0 })
    }
}

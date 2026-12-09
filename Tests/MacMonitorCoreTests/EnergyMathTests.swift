import Testing
import Foundation
@testable import MacMonitorCore

struct EnergyMathTests {
    func r(_ pid: Int32, _ e: UInt64 = 0, cpu: UInt64 = 0, wk: UInt64 = 0) -> EnergyReading {
        EnergyReading(pid: pid, billedEnergy: e, cpuTimeNs: cpu, wakeups: wk)
    }

    @Test func deltaOfBilledEnergy() {
        let s = EnergyMath.scores(previous: [1: r(1, 100_000_000)], current: [1: r(1, 350_000_000)],
                                  topFallback: [:], elapsed: 60, expected: 60)
        #expect(s == [1: 250.0])
    }

    @Test func fallsBackToCpuAndWakeups() {
        let s = EnergyMath.scores(previous: [1: r(1, 0, cpu: 0, wk: 0)],
                                  current: [1: r(1, 0, cpu: 2_000_000, wk: 10)],
                                  topFallback: [:], elapsed: 60, expected: 60)
        #expect(abs(s[1]! - 2.1) < 1e-9)
    }

    @Test func discardsDeltaAcrossSleepGap() {
        let s = EnergyMath.scores(previous: [1: r(1, 100)], current: [1: r(1, 350)],
                                  topFallback: [7: 2.0], elapsed: 400, expected: 60)
        #expect(s.isEmpty)
    }

    @Test func nonPositiveElapsedIsEmpty() {
        #expect(EnergyMath.scores(previous: [1: r(1, 1)], current: [1: r(1, 9)],
                                  topFallback: [:], elapsed: 0, expected: 60).isEmpty)
    }

    @Test func negativeDeltaDropped() {
        let s = EnergyMath.scores(previous: [1: r(1, 500)], current: [1: r(1, 100)],
                                  topFallback: [:], elapsed: 60, expected: 60)
        #expect(s[1] == nil)
    }

    @Test func topFallbackUsedForUnreadablePid() {
        let s = EnergyMath.scores(previous: [:], current: [:],
                                  topFallback: [7: 2.0], elapsed: 60, expected: 60)
        #expect(s == [7: 1200])
    }

    @Test func newPidHasNoBaselineAndExitedPidIgnored() {
        let s = EnergyMath.scores(previous: [2: r(2, 10)], current: [3: r(3, 99)],
                                  topFallback: [:], elapsed: 60, expected: 60)
        #expect(s.isEmpty)
    }
}

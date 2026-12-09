import Foundation

public struct EnergyMath {
    /// Weight of one wakeup relative to one millisecond of CPU time (fallback scoring only).
    static let wakeupWeight = 0.01

    /// Per-pid energy scores for one interval, all in rough estimated millijoules (mJ).
    /// These are estimates only; the three sources are calibrated approximately to a common unit.
    /// - billed energy delta (nJ / 1e6) when it is > 0, else cpu ms + wakeups * 0.01
    /// - pids absent from `current` but present in `topFallback` use power * elapsed * 10
    /// - pids new in `current` have no baseline and get no score; exited pids are ignored
    /// - negative deltas (pid reuse) are dropped
    public static func scores(previous: [Int32: EnergyReading],
                              current: [Int32: EnergyReading],
                              topFallback: [Int32: Double],
                              elapsed: TimeInterval,
                              expected: TimeInterval) -> [Int32: Double] {
        guard elapsed > 0, elapsed <= 3 * expected else { return [:] }
        var out: [Int32: Double] = [:]
        for (pid, cur) in current {
            guard let prev = previous[pid] else { continue }
            guard cur.billedEnergy >= prev.billedEnergy,
                  cur.cpuTimeNs >= prev.cpuTimeNs,
                  cur.wakeups >= prev.wakeups else { continue }
            let billed = cur.billedEnergy - prev.billedEnergy
            if billed > 0 {
                out[pid] = Double(billed) / 1e6
            } else {
                let cpuMs = Double(cur.cpuTimeNs - prev.cpuTimeNs) / 1e6
                let wk = Double(cur.wakeups - prev.wakeups)
                out[pid] = cpuMs + wk * wakeupWeight
            }
        }
        for (pid, power) in topFallback where current[pid] == nil && power > 0 {
            out[pid] = power * elapsed * 10
        }
        return out
    }
}

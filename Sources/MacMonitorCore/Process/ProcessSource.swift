import Foundation
import Darwin

public protocol ProcessSource: Sendable {
    func allPIDs() -> [Int32]
    func executablePath(pid: Int32) -> String?
    func arguments(pid: Int32) -> [String]?
    func energy(pid: Int32) -> EnergyReading?
    /// Process start time in microseconds since 1970, or nil when the pid is gone or unreadable.
    func startTime(pid: Int32) -> UInt64?
    /// Parent pid, or nil when the pid is gone or unreadable.
    func parentPID(pid: Int32) -> Int32?
    func topPower() -> [Int32: Double]
}

public struct LibprocProcessSource: ProcessSource {
    public init() {}

    public func allPIDs() -> [Int32] {
        // proc_listallpids returns a count of pids, not bytes.
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        // Headroom: processes may spawn between the two calls.
        let slots = Int(n) + 256
        var pids = [Int32](repeating: 0, count: slots)
        let got = proc_listallpids(&pids, Int32(slots * MemoryLayout<Int32>.size))
        guard got > 0 else { return [] }
        return pids.prefix(Int(got)).filter { $0 > 0 }
    }

    public func executablePath(pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return nil }
        return String(decoding: buf.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    public func arguments(pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var argMax: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctl(&mib, 2, &argMax, &size, nil, 0) == 0, argMax > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(argMax))
        var len = buffer.count
        var mib2: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        guard sysctl(&mib2, 3, &buffer, &len, nil, 0) == 0, len > 0 else { return nil }
        return ProcArgs.parse(Array(buffer.prefix(len)))?.arguments
    }

    public func energy(pid: Int32) -> EnergyReading? {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard rc == 0 else { return nil }
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let ticks = info.ri_user_time &+ info.ri_system_time
        let ns = tb.denom == 0 ? ticks
            : UInt64((Double(ticks) * Double(tb.numer) / Double(tb.denom)).rounded())
        return EnergyReading(pid: pid, billedEnergy: info.ri_billed_energy,
                             cpuTimeNs: ns,
                             wakeups: info.ri_interrupt_wkups &+ info.ri_pkg_idle_wkups)
    }

    public func startTime(pid: Int32) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec
    }

    public func parentPID(pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid >= 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(bitPattern: info.pbi_ppid)
    }

    /// Costs ~2 s of CPU; call only for pids whose rusage read failed.
    public func topPower() -> [Int32: Double] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/top")
        p.arguments = ["-l", "2", "-s", "1", "-stats", "pid,power"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return [:] }

        let timedOut = TimeoutFlag()
        let killer = DispatchWorkItem {
            timedOut.set()
            if p.isRunning { p.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: killer)

        // Read to EOF before waiting, so a full pipe buffer cannot deadlock top.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        if timedOut.value { return [:] }
        guard let text = String(data: data, encoding: .utf8) else { return [:] }
        return TopParser.parsePower(text)
    }
}

final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}

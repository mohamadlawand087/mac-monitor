import Testing
import Foundation
@testable import MacMonitorCore

struct ProcessSourceTests {
    @Test func listsOwnProcess() {
        let src = LibprocProcessSource()
        let me = getpid()
        #expect(src.allPIDs().contains(me))
        #expect(src.executablePath(pid: me) != nil)
        #expect(src.energy(pid: me) != nil)
        #expect(src.arguments(pid: me)?.isEmpty == false)
    }

    @Test func startTimeOfOwnProcess() throws {
        let start = try #require(LibprocProcessSource().startTime(pid: getpid()))
        let nowMicros = UInt64(Date().timeIntervalSince1970 * 1_000_000)
        #expect(start > 0)
        #expect(start < nowMicros)
        #expect(LibprocProcessSource().startTime(pid: getpid()) == start)
    }

    @Test func skipsProcessThatExitsBetweenListAndLookup() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["0"]
        try p.run()
        p.waitUntilExit()
        let src = LibprocProcessSource()
        #expect(src.executablePath(pid: p.processIdentifier) == nil)
        #expect(src.energy(pid: p.processIdentifier) == nil)
        #expect(src.arguments(pid: p.processIdentifier) == nil)
        #expect(src.startTime(pid: p.processIdentifier) == nil)
    }

    @Test func listsMostProcesses() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-A", "-o", "pid="]
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let psCount = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).count
        let mine = LibprocProcessSource().allPIDs().count
        #expect(abs(Double(mine) - Double(psCount)) <= Double(psCount) * 0.1)
        print("pid counts: allPIDs=\(mine) ps=\(psCount)")
    }

    @Test func includesSpawnedChild() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["5"]
        try p.run()
        defer { p.terminate() }
        #expect(LibprocProcessSource().allPIDs().contains(p.processIdentifier))
    }

    @Test func readsChildArgumentsExactly() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        let long = String(repeating: "x", count: 20_000)
        p.arguments = ["-c", "sleep 5", "arg one", long, ""]
        try p.run()
        defer { p.terminate() }
        let args = try #require(LibprocProcessSource().arguments(pid: p.processIdentifier))
        #expect(args == ["/bin/sh", "-c", "sleep 5", "arg one", long, ""])
    }

    @Test func topPowerReturnsWithoutCrash() {
        let r = LibprocProcessSource().topPower()
        #expect(!r.isEmpty)
    }

    @Test func onBatteryDoesNotCrash() {
        _ = PowerSource.isOnBattery()
    }
}

@Test func parentPIDOfSelfIsGetppid() {
    #expect(LibprocProcessSource().parentPID(pid: getpid()) == getppid())
    #expect(LibprocProcessSource().parentPID(pid: -5) == nil)
}

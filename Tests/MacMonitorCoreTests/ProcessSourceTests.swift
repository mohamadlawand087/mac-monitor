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
    }

    @Test func topPowerReturnsWithoutCrash() {
        let r = LibprocProcessSource().topPower()
        #expect(!r.isEmpty)
    }

    @Test func onBatteryDoesNotCrash() {
        _ = PowerSource.isOnBattery()
    }
}

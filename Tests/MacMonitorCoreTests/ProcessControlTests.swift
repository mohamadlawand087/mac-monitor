import Testing
import Foundation
@testable import MacMonitorCore

@Suite struct ProcessControlTests {
    let me: uid_t = 501
    let myPID: Int32 = 999

    func identity(_ category: SignatureCategory, bundle: String? = nil, path: String = "/usr/local/bin/tool") -> Identity {
        Identity(key: "k", kind: .signed, displayName: "tool", path: path, category: category,
                 teamID: nil, signer: nil, appBundlePath: bundle)
    }

    func plan(_ id: Identity, _ pids: [Int32], owners: [Int32: uid_t]) -> QuitPlan {
        ProcessControl.plan(identity: id, runningPIDs: pids, ownerUID: { owners[$0] }, myUID: me, myPID: myPID)
    }

    @Test func backgroundProgramOwnedByUserIsSignalled() {
        #expect(plan(identity(.developerID), [10, 11], owners: [10: 501, 11: 501]) == .signal(pids: [10, 11]))
    }

    @Test func thirdPartyAppUsesAppQuit() {
        let id = identity(.developerID, bundle: "/Applications/Firefox.app")
        #expect(plan(id, [20], owners: [20: 501]) == .app(bundlePath: "/Applications/Firefox.app", pids: [20]))
    }

    @Test func appleDaemonIsNeverOffered() {
        #expect(plan(identity(.apple, path: "/usr/libexec/airportd"), [30], owners: [30: 501])
                == .unavailable(.partOfMacOS))
    }

    @Test func appleAppIsOfferedAsAppQuit() {
        let id = identity(.apple, bundle: "/System/Applications/Mail.app")
        #expect(plan(id, [40], owners: [40: 501]) == .app(bundlePath: "/System/Applications/Mail.app", pids: [40]))
    }

    @Test func otherUsersProcessesAreNotOffered() {
        #expect(plan(identity(.developerID), [50], owners: [50: 0]) == .unavailable(.otherUser))
    }

    @Test func onlyOwnedPIDsAreIncluded() {
        #expect(plan(identity(.unsigned), [60, 61], owners: [60: 501, 61: 0]) == .signal(pids: [60]))
    }

    @Test func notRunning() {
        #expect(plan(identity(.developerID), [], owners: [:]) == .unavailable(.notRunning))
    }

    @Test func monitorNeverQuitsItself() {
        #expect(plan(identity(.developerID), [myPID], owners: [myPID: 501]) == .unavailable(.isMonitor))
        #expect(plan(identity(.developerID), [myPID, 70], owners: [myPID: 501, 70: 501]) == .signal(pids: [70]))
    }

    @Test func signalRechecksOwnerAndPathBeforeSending() {
        // 80: still ours and same program. 81: now owned by root. 82: pid reused by another program. 83: gone.
        let owners: [Int32: uid_t] = [80: 501, 81: 0, 82: 501]
        let paths: [Int32: String] = [80: "/usr/local/bin/tool", 81: "/usr/local/bin/tool", 82: "/bin/other"]
        var sent: [(Int32, Int32)] = []
        let failed = ProcessControl.signal([80, 81, 82, 83, myPID], force: false, expectedPath: "/usr/local/bin/tool",
                                           ownerUID: { owners[$0] }, path: { paths[$0] }, myUID: me, myPID: myPID,
                                           send: { pid, sig in sent.append((pid, sig)); return 0 })
        #expect(sent.map(\.0) == [80])
        #expect(sent.map(\.1) == [SIGTERM])
        #expect(failed == [81, 82, 83, myPID])
    }

    @Test func forceSendsSIGKILL() {
        var sigs: [Int32] = []
        _ = ProcessControl.signal([90], force: true, expectedPath: "/x", ownerUID: { _ in 501 }, path: { _ in "/x" },
                                  myUID: me, myPID: myPID, send: { _, s in sigs.append(s); return 0 })
        #expect(sigs == [SIGKILL])
    }

    @Test func keepAliveItemsIgnoresRemovedAndNonKeepAlive() {
        func rec(_ id: Int64, keepAlive: Bool, removed: Bool) -> StartupItemRecord {
            StartupItemRecord(id: id,
                              item: StartupItem(plistPath: "/L/\(id).plist", label: "l\(id)", program: "/x",
                                                arguments: [], runAtLoad: true, keepAlive: keepAlive, contentHash: "h"),
                              identityID: 1, firstSeen: Date(), changedAt: nil,
                              removedAt: removed ? Date() : nil, known: true, baseline: true)
        }
        let items = [rec(1, keepAlive: true, removed: false), rec(2, keepAlive: false, removed: false),
                     rec(3, keepAlive: true, removed: true)]
        #expect(ProcessControl.keepAliveItems(items).map(\.id) == [1])
    }

    @Test func realOwnerOfOwnProcess() {
        #expect(ProcessControl.ownerUID(pid: getpid()) == getuid())
    }
}

import Foundation
import Darwin

/// What the dashboard may offer for quitting one identity.
public enum QuitPlan: Sendable, Equatable {
    /// A bundled app: the app layer asks it to quit through NSRunningApplication (and only offers
    /// it if that app is a regular, Dock-visible app). `pids` are the owner's processes, as fallback.
    case app(bundlePath: String, pids: [Int32])
    /// A background program owned by the owner: SIGTERM, or SIGKILL for Force Quit.
    case signal(pids: [Int32])
    case unavailable(QuitUnavailable)
}

public enum QuitUnavailable: Sendable, Equatable {
    case partOfMacOS
    case notRunning
    /// Owned by root or another user: stopping it would need an admin password.
    case otherUser
    case isMonitor
}

/// Owner-triggered quitting. Nothing here runs automatically.
public enum ProcessControl {
    public static func plan(identity: Identity, runningPIDs: [Int32],
                            ownerUID: (Int32) -> uid_t?, myUID: uid_t, myPID: Int32) -> QuitPlan {
        let others = runningPIDs.filter { $0 != myPID }
        if others.isEmpty {
            return .unavailable(runningPIDs.isEmpty ? .notRunning : .isMonitor)
        }
        let owned = others.filter { ownerUID($0) == myUID }
        if identity.category == .apple {
            // macOS's own daemons are never offered; Apple *apps* (Mail, Safari) may be.
            guard let bundle = identity.appBundlePath, !owned.isEmpty else { return .unavailable(.partOfMacOS) }
            return .app(bundlePath: bundle, pids: owned)
        }
        guard !owned.isEmpty else { return .unavailable(.otherUser) }
        if let bundle = identity.appBundlePath { return .app(bundlePath: bundle, pids: owned) }
        return .signal(pids: owned)
    }

    /// Sends SIGTERM (or SIGKILL when `force`) to each pid, re-checking just before sending that it
    /// is still the owner's, still the expected program (pids get reused), and not the monitor.
    /// Returns the pids that were skipped or failed.
    @discardableResult
    public static func signal(_ pids: [Int32], force: Bool, expectedPath: String,
                              ownerUID: (Int32) -> uid_t? = ProcessControl.ownerUID(pid:),
                              path: (Int32) -> String? = { LibprocProcessSource().executablePath(pid: $0) },
                              myUID: uid_t = getuid(), myPID: Int32 = getpid(),
                              send: (Int32, Int32) -> Int32 = { Darwin.kill($0, $1) }) -> [Int32] {
        var failed: [Int32] = []
        for pid in pids {
            guard pid > 1, pid != myPID, ownerUID(pid) == myUID, path(pid) == expectedPath,
                  send(pid, force ? SIGKILL : SIGTERM) == 0 else {
                failed.append(pid)
                continue
            }
        }
        return failed
    }

    /// The real user id owning a process, from proc_bsdinfo.
    public static func ownerUID(pid: Int32) -> uid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_uid
    }

    /// Startup items that launchd keeps alive: quitting their program only restarts it.
    public static func keepAliveItems(_ items: [StartupItemRecord]) -> [StartupItemRecord] {
        items.filter { $0.removedAt == nil && $0.item.keepAlive }
    }
}

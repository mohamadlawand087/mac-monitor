import AppKit
import MacMonitorCore
import os

private let log = Logger(subsystem: "com.macmonitor.app", category: "quit")

/// What Quit / Force Quit would do for one identity right now.
struct QuitStatus {
    enum Method {
        /// Regular (Dock) apps at the bundle: ask them to quit like Cmd-Q, or force quit.
        case app([NSRunningApplication])
        /// Background processes owned by the owner: SIGTERM / SIGKILL.
        case signal([Int32])
        case unavailable(String)
    }

    var identity: Identity
    var method: Method
    /// Startup items that launchd keeps alive with this program: quitting only restarts it.
    var keepAlive: [StartupItemRecord]

    var canQuit: Bool {
        if case .unavailable = method { return false }
        return true
    }

    var unavailableReason: String? {
        if case .unavailable(let why) = method { return why }
        return nil
    }

    var keepAliveWarning: String? {
        guard let first = keepAlive.first else { return nil }
        let name = first.item.label ?? (first.item.plistPath as NSString).lastPathComponent
        return "Keeps restarting: launchd starts it again because of the startup item \u{201C}\(Display.text(name))\u{201D}. Quitting only stops it briefly."
    }

    var runningSummary: String {
        switch method {
        case .app(let apps): apps.count == 1 ? "Running" : "\(apps.count) copies running"
        case .signal(let pids): pids.count == 1 ? "1 process running" : "\(pids.count) processes running"
        case .unavailable: "—"
        }
    }
}

extension AppModel {
    /// Works out what may be quit for an identity. Never quits anything itself.
    func quitStatus(identityID: Int64) async -> QuitStatus? {
        guard let store, let engine else { return nil }
        let pids = await engine.runningPIDs(identityID: identityID)
        let loaded = await Task.detached { () -> (IdentityRecord, [StartupItemRecord])? in
            do {
                guard let rec = try store.identity(id: identityID) else { return nil }
                return (rec, try store.startupItems(forIdentityID: identityID))
            } catch {
                log.error("quit status load failed: \(String(describing: error), privacy: .public)")
                return nil
            }
        }.value
        guard let (rec, items) = loaded else { return nil }
        let identity = rec.identity
        let plan = ProcessControl.plan(identity: identity, runningPIDs: pids,
                                       ownerUID: ProcessControl.ownerUID(pid:), myUID: getuid(), myPID: getpid())
        let method: QuitStatus.Method
        switch plan {
        case .app(let bundle, let owned):
            let target = URL(fileURLWithPath: bundle).standardizedFileURL.path
            let apps = NSWorkspace.shared.runningApplications.filter {
                $0.activationPolicy == .regular && $0.bundleURL?.standardizedFileURL.path == target
                    && $0.processIdentifier != getpid()
            }
            if !apps.isEmpty {
                method = .app(apps)
            } else if identity.category == .apple {
                method = .unavailable("Part of macOS — not offered.")
            } else {
                method = .signal(owned)
            }
        case .signal(let owned):
            method = .signal(owned)
        case .unavailable(let why):
            switch why {
            case .partOfMacOS: method = .unavailable("Part of macOS — not offered.")
            case .notRunning: method = .unavailable("Not running right now.")
            case .otherUser: method = .unavailable("Runs as the system or another user — stopping it needs an admin password.")
            case .isMonitor: method = .unavailable("This is Mac Monitor itself.")
            }
        }
        return QuitStatus(identity: identity, method: method, keepAlive: ProcessControl.keepAliveItems(items))
    }

    /// Owner-triggered Quit / Force Quit. Returns a one-line result for the UI.
    func quit(identityID: Int64, force: Bool) async -> String {
        guard let status = await quitStatus(identityID: identityID) else { return "Couldn't read this program's details." }
        let name = Display.text(status.identity.displayName)
        var message: String
        switch status.method {
        case .unavailable(let why):
            return why
        case .app(let apps):
            let sent = apps.map { force ? $0.forceTerminate() : $0.terminate() }.filter { $0 }.count
            message = sent == 0 ? "\(name) didn't accept the request."
                : force ? "Force quit \(name)." : "Asked \(name) to quit."
        case .signal(let pids):
            let path = status.identity.path
            let failed = await Task.detached { ProcessControl.signal(pids, force: force, expectedPath: path) }.value
            let done = pids.count - failed.count
            message = done == 0 ? "Couldn't stop \(name): it may have already exited."
                : (force ? "Force quit " : "Sent quit to ") + (done == 1 ? "1 process" : "\(done) processes") + " of \(name)."
            if !failed.isEmpty, done > 0 { message += " \(failed.count) skipped." }
        }
        log.notice("owner quit identity \(identityID, privacy: .public) force=\(force, privacy: .public)")
        if let warning = status.keepAliveWarning { message += " " + warning }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            self?.refresh()
        }
        return message
    }
}

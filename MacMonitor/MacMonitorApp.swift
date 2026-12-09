import SwiftUI
import AppKit
import UserNotifications
import MacMonitorCore
import os

private let log = Logger(subsystem: "com.macmonitor.app", category: "app")

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model: AppModel
    private var storeError: String?

    override init() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacMonitor", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let store = try Store(url: dir.appendingPathComponent("monitor.sqlite"))
            let notifier = Notifier(store: store)
            let inspector = SecStaticCodeInspector()
            let resolver = IdentityResolver(signature: { inspector.inspect(path: $0) },
                                            fileHash: { SecStaticCodeInspector.sha256(ofFileAt: $0) })
            let processes = LibprocProcessSource()
            let engine = MonitorEngine(
                store: store, processes: processes, resolver: resolver,
                scanner: PersistenceScanner(home: NSHomeDirectory()),
                rules: AlertRules(devFolders: DevFolderMatcher(projectRoots: [], home: NSHomeDirectory())),
                sink: notifier, provenance: ProvenanceInspector(processes: processes))
            model = AppModel(store: store, engine: engine, notifier: notifier)
            notifier.model = model
        } catch {
            log.error("store open failed: \(String(describing: error), privacy: .public)")
            model = AppModel(store: nil, engine: nil, notifier: nil)
            storeError = String(describing: error)
        }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let storeError {
            let alert = NSAlert()
            alert.messageText = "Mac Monitor cannot open its database"
            alert.informativeText = "Monitoring is disabled.\n\n\(storeError)"
            alert.alertStyle = .critical
            alert.runModal()
            return
        }
        guard let store = model.store, let engine = model.engine, let notifier = model.notifier else { return }
        UNUserNotificationCenter.current().delegate = notifier
        LoginItem.initializeIfNeeded(store: store)
        model.refresh()
        // The permission prompt blocks until answered, so it must not gate the engine.
        Task { await notifier.setUp() }
        Task {
            await engine.start()
            model.refresh()
        }
    }
}

@main
struct MacMonitorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: delegate.model)
        } label: {
            MenuBarIcon(model: delegate.model)
        }
        .menuBarExtraStyle(.window)

        Window("Mac Monitor", id: "dashboard") {
            Text("Dashboard")
                .frame(minWidth: 480, minHeight: 320)
        }
    }
}

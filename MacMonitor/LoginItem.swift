import ServiceManagement
import MacMonitorCore
import os

private let log = Logger(subsystem: "com.macmonitor.app", category: "loginitem")

/// Thin wrapper around `SMAppService.mainApp`.
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func setEnabled(_ on: Bool) throws {
        if on {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    /// Registers the app as a login item once, on the very first launch.
    static func initializeIfNeeded(store: Store) {
        guard (try? store.setting("loginItemInitialized")) != "1" else { return }
        do {
            try setEnabled(true)
        } catch {
            log.error("login item register failed: \(String(describing: error), privacy: .public)")
        }
        do {
            try store.setSetting("loginItemInitialized", "1")
        } catch {
            log.error("saving loginItemInitialized failed: \(String(describing: error), privacy: .public)")
        }
    }
}

import AppKit
import UserNotifications
import MacMonitorCore
import os

private let log = Logger(subsystem: "com.macmonitor.app", category: "notifier")

/// Posts flags as user notifications and routes notification clicks back into `AppModel`.
final class Notifier: NSObject, AlertSink, UNUserNotificationCenterDelegate, @unchecked Sendable {
    private let store: Store
    @MainActor weak var model: AppModel?

    init(store: Store) {
        self.store = store
        super.init()
    }

    /// Asks for permission once (first launch) and records whether notifications are denied.
    @MainActor
    func setUp() async {
        let center = UNUserNotificationCenter.current()
        if (try? store.setting("notificationsRequested")) != "1" {
            do {
                _ = try await center.requestAuthorization(options: [.alert, .sound])
            } catch {
                log.error("authorization request failed: \(String(describing: error), privacy: .public)")
            }
            try? store.setSetting("notificationsRequested", "1")
        }
        let settings = await center.notificationSettings()
        model?.notificationsDenied = settings.authorizationStatus == .denied
    }

    private var enabled: Bool {
        let v = (try? store.setting("notificationsEnabled")) ?? nil
        return v != "0" && v != "false"
    }

    // MARK: AlertSink

    func deliver(_ flag: FlagRecord) async {
        if enabled {
            let content = UNMutableNotificationContent()
            content.title = flag.title
            content.body = flag.detail
            content.sound = .default
            content.userInfo = ["flagID": flag.id]
            await post(content, id: "flag-\(flag.id)")
        }
        await MainActor.run { model?.refresh() }
    }

    func deliverSummary(title: String, body: String) async {
        guard enabled else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        await post(content, id: "summary-\(UUID().uuidString)")
    }

    private func post(_ content: UNMutableNotificationContent, id: String) async {
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            log.error("posting notification failed: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        let flagID = (response.notification.request.content.userInfo["flagID"] as? NSNumber)?.int64Value
        await MainActor.run {
            model?.openDashboard(flagID: flagID)
        }
    }
}

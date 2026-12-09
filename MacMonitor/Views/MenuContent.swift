import SwiftUI
import MacMonitorCore

struct MenuContent: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Top energy use (last hour)").font(.headline)
            if model.topNow.isEmpty {
                Text("Collecting data…").foregroundStyle(.secondary)
            } else {
                ForEach(Array(model.topNow.enumerated()), id: \.offset) { _, row in
                    HStack {
                        Text(row.groupName).lineLimit(1)
                        Spacer()
                        Text(row.share, format: .percent.precision(.fractionLength(0)))
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            }
            Divider()
            if model.notificationsDenied {
                Text("Notifications are turned off for Mac Monitor in System Settings.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.unreviewedCount > 0 {
                Button("\(model.unreviewedCount) items to review") {
                    model.openDashboard(section: "flagged")
                }
            }
            Button("Open Dashboard") { model.openDashboard() }
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
        }
        .padding(12)
        .frame(width: 280)
        .onAppear { model.viewAppeared() }
        .onDisappear { model.viewDisappeared() }
    }
}

/// Menu bar icon. Always alive, so it also opens the dashboard when asked to.
struct MenuBarIcon: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(systemName: model.unreviewedCount > 0 ? "exclamationmark.triangle" : "bolt.badge.clock")
            .onChange(of: model.pendingOpenDashboard) { _, pending in
                guard pending else { return }
                model.pendingOpenDashboard = false
                openWindow(id: "dashboard")
                NSApp.activate()
            }
    }
}

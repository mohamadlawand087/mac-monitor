import SwiftUI
import MacMonitorCore

@main
struct MacMonitorApp: App {
    var body: some Scene {
        MenuBarExtra("Mac Monitor", systemImage: "bolt.badge.clock") {
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
        }
    }
}

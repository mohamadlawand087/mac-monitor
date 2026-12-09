import SwiftUI
import AppKit
import MacMonitorCore
import os

private let log = Logger(subsystem: "com.macmonitor.app", category: "settings")

struct SettingsTab: View {
    let model: AppModel

    @State private var launchAtLogin = LoginItem.isEnabled
    @State private var loginError: String?
    @State private var notificationsOn = true
    @State private var interval: Int?
    @State private var roots: [String] = []
    @State private var confirmReset = false
    @State private var saveError: String?

    private static let intervals: [Int] = [30, 120, 300]
    private static let suggestedRoots = ["~/Developer", "~/Projects", "~/Desktop/work"]

    var body: some View {
        Form {
            Section("General") {
                Toggle("Launch at login", isOn: Binding(get: { launchAtLogin }, set: setLaunchAtLogin))
                if let loginError {
                    Text(loginError).font(.caption).foregroundStyle(.red)
                }
                Toggle("Notifications", isOn: Binding(get: { notificationsOn }, set: setNotifications))
                if model.notificationsDenied {
                    Text("Notifications are off — enable them in System Settings to be alerted.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Picker("Energy sample interval", selection: Binding(get: { interval }, set: setInterval)) {
                    Text("Auto (60 s on power, 120 s on battery)").tag(Int?.none)
                    ForEach(Self.intervals, id: \.self) { s in
                        Text("\(s) s").tag(Int?.some(s))
                    }
                }
            }

            Section {
                if roots.isEmpty {
                    Text("No project folders").foregroundStyle(.secondary)
                }
                ForEach(roots, id: \.self) { root in
                    HStack {
                        Image(systemName: "folder").foregroundStyle(.secondary)
                        Text(Display.text(root)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button {
                            saveRoots(roots.filter { $0 != root })
                        } label: {
                            Label("Remove", systemImage: "minus.circle")
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Remove this folder")
                    }
                }
                HStack {
                    Button("Add Folder…", action: addFolder)
                    ForEach(suggestions, id: \.self) { path in
                        Button("Add " + Display.text((path as NSString).abbreviatingWithTildeInPath)) {
                            saveRoots(roots + [path])
                        }
                    }
                }
            } header: {
                Text("Project folders")
            } footer: {
                Text("Ad-hoc and unsigned programs inside .build, target, bin or obj folders under these folders, or in Xcode DerivedData, are tagged \"dev build\" and never notified.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Data") {
                LabeledContent("Data folder") {
                    HStack {
                        Text(Display.text(AppModel.dataDirectory.path))
                            .lineLimit(1).truncationMode(.middle)
                            .textSelection(.enabled)
                        Button("Reveal in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([AppModel.dataDirectory])
                        }
                    }
                }
                HStack {
                    Button("Reset baseline…") { confirmReset = true }
                        .disabled(model.resettingBaseline || model.engine == nil)
                    if model.resettingBaseline {
                        ProgressView().controlSize(.small)
                        Text("Taking a new baseline…").foregroundStyle(.secondary)
                    }
                }
                if let saveError {
                    Text(saveError).font(.caption).foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Reset the baseline?", isPresented: $confirmReset) {
            Button("Reset baseline", role: .destructive, action: resetBaseline)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Monitoring stops, a new baseline of running programs, startup items and installed apps is taken silently, then monitoring starts again.")
        }
        .task { await load() }
    }

    private var suggestions: [String] {
        Self.suggestedRoots.map { ($0 as NSString).expandingTildeInPath }.filter { path in
            var isDir: ObjCBool = false
            return !roots.contains(path)
                && FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    // MARK: Load

    private func load() async {
        guard let store = model.store else { return }
        let values = await Task.detached { () -> (String?, String?, String?) in
            ((try? store.setting("notificationsEnabled")) ?? nil,
             (try? store.setting("sampleIntervalSeconds")) ?? nil,
             (try? store.setting("projectRoots")) ?? nil)
        }.value
        notificationsOn = values.0 != "0" && values.0 != "false"
        interval = values.1.flatMap { Int($0) }
        roots = values.2.flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? []
        launchAtLogin = LoginItem.isEnabled
    }

    // MARK: Writes

    private func setLaunchAtLogin(_ on: Bool) {
        do {
            try LoginItem.setEnabled(on)
            loginError = nil
        } catch {
            loginError = "Could not change the login item: \(error.localizedDescription)"
            log.error("login item change failed: \(String(describing: error), privacy: .public)")
        }
        launchAtLogin = LoginItem.isEnabled
    }

    private func setNotifications(_ on: Bool) {
        notificationsOn = on
        write("notificationsEnabled", on ? "1" : "0")
    }

    private func setInterval(_ seconds: Int?) {
        interval = seconds
        write("sampleIntervalSeconds", seconds.map(String.init))
    }

    private func write(_ key: String, _ value: String?, then: (@Sendable () async -> Void)? = nil) {
        guard let store = model.store else { return }
        Task {
            do {
                try await Task.detached { try store.setSetting(key, value) }.value
                saveError = nil
                await then?()
            } catch {
                saveError = "Could not save the setting: \(error.localizedDescription)"
                log.error("saving \(key, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func saveRoots(_ new: [String]) {
        roots = new
        guard let data = try? JSONEncoder().encode(new) else { return }
        let engine = model.engine
        write("projectRoots", String(decoding: data, as: UTF8.self)) {
            await engine?.reloadSettings()
        }
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose folders that contain your projects."
        guard panel.runModal() == .OK else { return }
        let added = panel.urls.map(\.path).filter { !roots.contains($0) }
        guard !added.isEmpty else { return }
        saveRoots(roots + added)
    }

    // MARK: Reset baseline

    private func resetBaseline() {
        guard !model.resettingBaseline, let engine = model.engine, let store = model.store else { return }
        model.resettingBaseline = true
        Task {
            await engine.stop()
            do {
                try await Task.detached { try store.setSetting("baselineComplete", nil) }.value
                saveError = nil
            } catch {
                saveError = "Could not clear the baseline: \(error.localizedDescription)"
                log.error("clearing baselineComplete failed: \(String(describing: error), privacy: .public)")
            }
            // Re-reads baselineComplete, takes the baseline when it is missing, then resumes the loops.
            await engine.start()
            model.resettingBaseline = false
            model.refresh()
        }
    }
}

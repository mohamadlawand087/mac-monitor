import SwiftUI
import MacMonitorCore
import os

private let log = Logger(subsystem: "com.macmonitor.app", category: "details")

/// Everything the Details panel reads from the store, loaded off the main thread.
struct DetailData: Sendable {
    var identity: IdentityRecord?
    var captured: CapturedProvenance?
    /// Startup items whose program is this identity.
    var runBy: [StartupItemRecord] = []
    /// Set when the panel describes a startup item.
    var startup: StartupItemRecord?
    var isDevBuild = false

    static func load(_ subject: DetailSubject, store: Store) throws -> DetailData {
        var d = DetailData()
        let identityID: Int64?
        switch subject {
        case .identity(let id):
            identityID = id
        case .startup(let id):
            d.startup = try store.startupItems().first { $0.id == id }
            identityID = d.startup?.identityID
        }
        if let identityID {
            d.identity = try store.identity(id: identityID)
            d.captured = try store.provenance(identityID: identityID)
            if case .identity = subject {
                d.runBy = try store.startupItems(forIdentityID: identityID)
            }
        }
        if let i = d.identity?.identity {
            d.isDevBuild = DevFolderMatcher.fromSettings(store).isDevBuild(i.scriptPath ?? i.path)
        }
        return d
    }
}

struct DetailsPanel: View {
    let model: AppModel
    let subject: DetailSubject?
    let openDetails: (DetailSubject) -> Void

    @State private var data: DetailData?
    @State private var onDemand: OnDemandProvenance?
    @State private var onDemandLoading = false
    @State private var failed = false

    var body: some View {
        Group {
            if let subject {
                if let data {
                    content(subject: subject, data: data)
                } else if failed {
                    ContentUnavailableView("Details unavailable", systemImage: "exclamationmark.triangle",
                                           description: Text("The database could not be read."))
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ContentUnavailableView("No selection", systemImage: "info.circle",
                                       description: Text("Select an app, flag or startup item to see where it came from."))
            }
        }
        .task(id: subject) { await load() }
    }

    // MARK: Loading

    private func load() async {
        data = nil
        onDemand = nil
        failed = false
        onDemandLoading = false
        guard let subject, let store = model.store else { return }
        let loaded = await Task.detached { () -> DetailData? in
            do {
                return try DetailData.load(subject, store: store)
            } catch {
                log.error("details load failed: \(String(describing: error), privacy: .public)")
                return nil
            }
        }.value
        guard !Task.isCancelled else { return }
        guard let loaded else {
            failed = true
            return
        }
        data = loaded
        guard let identity = loaded.identity?.identity, let inspector = model.provenance else { return }
        let path = identity.scriptPath ?? identity.path
        onDemandLoading = true
        // Runs pkgutil and a signature check: never on the main thread.
        let result = await Task.detached { inspector.onDemand(path: path) }.value
        guard !Task.isCancelled else { return }
        onDemand = result
        onDemandLoading = false
    }

    // MARK: Content

    @ViewBuilder
    private func content(subject: DetailSubject, data: DetailData) -> some View {
        Form {
            header(data)
            if let identity = data.identity {
                QuitSection(model: model, identityID: identity.id)
            }
            if let startup = data.startup {
                startupSection(startup)
            }
            originSection(data)
            trustSection(data)
            howItRunsSection(subject: subject, data: data)
            fileSection(data)
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func header(_ data: DetailData) -> some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: data.startup != nil ? "power.circle" : "app.dashed")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Display.text(title(data))).font(.headline).lineLimit(2)
                    HStack(spacing: 6) {
                        if let i = data.identity?.identity {
                            CategoryBadge(category: i.category, signer: i.signer).font(.caption)
                        }
                        if data.isDevBuild { DevBuildTag() }
                    }
                    if let line = data.captured.flatMap({ OriginSummary.line($0, now: Date()) }) {
                        Text(Display.text(line)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func title(_ data: DetailData) -> String? {
        if let s = data.startup {
            return s.item.label ?? (s.item.plistPath as NSString).lastPathComponent
        }
        return data.identity?.identity.displayName
    }

    // MARK: Startup item

    @ViewBuilder
    private func startupSection(_ s: StartupItemRecord) -> some View {
        Section("Startup item") {
            row("Label", s.item.label)
            row("Program", s.item.program)
            row("Arguments", s.item.arguments.isEmpty ? nil : s.item.arguments.joined(separator: " "))
            row("Runs at load", s.item.runAtLoad ? "Yes" : "No")
            row("Keeps alive", s.item.keepAlive ? "Yes" : "No")
            pathRow("Property list", s.item.plistPath)
            row("First seen", Display.date(s.firstSeen))
            row("Changed", s.changedAt.map(Display.date) ?? "Not since first seen")
            if let removed = s.removedAt {
                row("Removed", Display.date(removed))
            }
            row("Part of baseline", s.baseline ? "Yes" : "No")
            row("Known", s.known ? "Yes" : "No")
        }
    }

    // MARK: Origin

    @ViewBuilder
    private func originSection(_ data: DetailData) -> some View {
        let c = data.captured
        Section {
            row("Part of macOS", c.map { $0.onSealedSystemVolume ? "Yes (sealed system volume)" : "No" })
            row("Downloaded by", c?.quarantine?.agent)
            row("Download date", c?.quarantine?.date.map(Display.date))
            row("Download URL", c?.quarantine?.dataURL)
            row("Origin page", c?.quarantine?.originURL)
            if let froms = c?.whereFroms, !froms.isEmpty {
                ForEach(Array(froms.enumerated()), id: \.offset) { i, url in
                    row(i == 0 ? "Where from" : "", url)
                }
            } else {
                row("Where from", nil)
            }
            row("Provenance attribute", c.map { $0.hasProvenanceXattr ? "Present" : "Not present" })
            row("Homebrew", c?.homebrew.map { h in "\(h.name) \(h.version) (\(h.kind))" }
                ?? c.map { _ in "Not from Homebrew" })
            if let installed = c?.homebrew?.installedAt {
                row("Homebrew install", Display.date(installed))
            }
            row("Mac App Store", c.map { $0.appStore ? "Yes (has App Store receipt)" : "No" })
            row("Package receipt", packageReceipt)
            if let date = onDemand?.packageReceipt?.installDate {
                row("Package installed", Display.date(date))
            }
            if c == nil {
                Text("No origin clues were captured when this program was first seen.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Origin (as recorded on disk)")
        } footer: {
            Text("Origin details are recorded by macOS and installers and can be altered by software on this Mac.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var packageReceipt: String? {
        if onDemandLoading { return "Checking…" }
        guard let onDemand else { return nil }
        guard let r = onDemand.packageReceipt else { return "No installer receipt" }
        return r.version.map { r.id + " " + $0 } ?? r.id
    }

    // MARK: Trust

    @ViewBuilder
    private func trustSection(_ data: DetailData) -> some View {
        let i = data.identity?.identity
        Section("Trust") {
            LabeledContent("Category") {
                if let i {
                    CategoryBadge(category: i.category, signer: i.signer)
                } else {
                    Text(Display.unknown)
                }
            }
            row("Signer", i?.signer)
            row("Team", i?.teamID)
            row("Notarized", notarized)
        }
    }

    private var notarized: String? {
        if onDemandLoading { return "Checking…" }
        guard let onDemand else { return nil }
        return onDemand.notarized == true ? "Notarized (offline check — revocation not verified)" : "Not confirmed locally"
    }

    // MARK: How it runs

    @ViewBuilder
    private func howItRunsSection(subject: DetailSubject, data: DetailData) -> some View {
        Section {
            if case .startup = subject {
                LabeledContent("Runs program") {
                    if let identity = data.identity {
                        Button(Display.text(identity.identity.displayName)) {
                            openDetails(.identity(identity.id))
                        }
                        .buttonStyle(.link)
                        .help("Show this program's details")
                    } else {
                        Text(Display.text(data.startup?.item.program ?? data.startup?.item.arguments.first))
                    }
                }
            }
            if data.identity != nil {
                parentChain(data.captured)
            }
            if case .identity = subject {
                if data.runBy.isEmpty {
                    row("Startup items", "None")
                } else {
                    ForEach(Array(data.runBy.enumerated()), id: \.element.id) { i, item in
                        LabeledContent(i == 0 ? "Startup items" : "") {
                            Button(Display.text(item.item.label ?? (item.item.plistPath as NSString).lastPathComponent)) {
                                openDetails(.startup(item.id))
                            }
                            .buttonStyle(.link)
                            .help("Show this startup item's details")
                        }
                    }
                }
            }
        } header: {
            Text("How it runs")
        }
    }

    @ViewBuilder
    private func parentChain(_ c: CapturedProvenance?) -> some View {
        if let chain = c?.parentChain, !chain.isEmpty {
            ForEach(Array(chain.enumerated()), id: \.offset) { i, link in
                LabeledContent(i == 0 ? "Started by" : "") {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(Display.text(link.name) + " (pid \(link.pid))")
                        if let path = link.path {
                            Text(Display.text(path)).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                }
            }
        } else {
            row("Started by", nil)
        }
        Text("Seen ~3 s after launch; short-lived parents may be missing.")
            .font(.caption).foregroundStyle(.secondary)
    }

    // MARK: File

    @ViewBuilder
    private func fileSection(_ data: DetailData) -> some View {
        let i = data.identity
        Section("File") {
            pathRow("Path", i?.identity.path)
            if let script = i?.identity.scriptPath {
                pathRow("Script", script)
            }
            if let bundle = i?.identity.appBundlePath {
                pathRow("App", bundle)
            }
            row("Bundle ID", onDemandLoading ? "Checking…" : onDemand?.bundleID)
            row("Bundle version", onDemandLoading ? "Checking…" : onDemand?.bundleVersion)
            row("Created", data.captured?.fileCreated.map(Display.date))
            row("Modified", data.captured?.fileModified.map(Display.date))
            row("First seen", i.map { Display.date($0.firstSeen) })
            row("Dev build", data.isDevBuild ? "Yes (under a project build folder)" : "No")
        }
    }

    // MARK: Rows

    /// A labelled value; nil or empty shows "Unknown". Values are sanitized and capped.
    private func row(_ label: String, _ value: String?) -> some View {
        LabeledContent(label) {
            Text(Display.text(value))
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    private func pathRow(_ label: String, _ path: String?) -> some View {
        LabeledContent(label) {
            VStack(alignment: .trailing, spacing: 2) {
                Text(Display.text(path))
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
                if let path, path.hasPrefix("/") {
                    Button("Reveal in Finder") { model.reveal(path: path) }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
        }
    }
}

/// "Running" section: what is running, the keep-alive warning, and Quit / Force Quit.
/// Only the owner's click quits anything.
struct QuitSection: View {
    let model: AppModel
    let identityID: Int64

    @State private var status: QuitStatus?
    @State private var message: String?
    @State private var confirmForce = false
    @State private var busy = false

    var body: some View {
        Section("Running") {
            if let status {
                LabeledContent("Status", value: status.runningSummary)
                if let why = status.unavailableReason {
                    Text(why).font(.caption).foregroundStyle(.secondary)
                }
                if let warning = status.keepAliveWarning {
                    Label(warning, systemImage: "arrow.clockwise")
                        .font(.caption).foregroundStyle(.orange)
                }
                if status.canQuit {
                    HStack {
                        Button("Quit") { run(force: false) }
                        Button("Force Quit…", role: .destructive) { confirmForce = true }
                    }
                    .disabled(busy)
                }
                if let message {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: TaskKey(id: identityID, generation: model.refreshGeneration)) {
            status = await model.quitStatus(identityID: identityID)
        }
        .onChange(of: identityID) { message = nil }
        .confirmationDialog("Force quit \(Display.text(status?.identity.displayName))?",
                            isPresented: $confirmForce) {
            Button("Force Quit", role: .destructive) { run(force: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Unsaved work in it will be lost.")
        }
    }

    private struct TaskKey: Hashable { var id: Int64; var generation: Int }

    private func run(force: Bool) {
        busy = true
        Task {
            message = await model.quit(identityID: identityID, force: force)
            try? await Task.sleep(for: .seconds(1.5))
            status = await model.quitStatus(identityID: identityID)
            busy = false
        }
    }
}

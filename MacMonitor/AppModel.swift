import AppKit
import Observation
import MacMonitorCore
import os

private let log = Logger(subsystem: "com.macmonitor.app", category: "model")

@MainActor @Observable
final class AppModel {
    let store: Store?
    let engine: MonitorEngine?
    let notifier: Notifier?
    /// Runs the on-demand provenance checks (pkgutil, notarization) for the Details panel.
    let provenance: ProvenanceInspector?

    /// `~/Library/Application Support/MacMonitor`, where the database lives.
    nonisolated static let dataDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/MacMonitor", isDirectory: true)

    var topNow: [AppEnergyRow] = []
    var unreviewedCount = 0
    var flags: [FlagRecord] = []
    var notificationsDenied = false
    var selectedFlagID: Int64?
    /// Set by the notifier or menu; the menu bar label view opens the dashboard and clears it.
    var pendingOpenDashboard = false
    /// Section the dashboard should show when it opens (e.g. "flagged").
    var requestedSection: String?
    /// Bumped after every refresh, so dashboard tabs reload their own queries on the same beat.
    var refreshGeneration = 0
    /// True while "Reset baseline" runs. Lives here, not in the view, so leaving the Settings tab
    /// mid-reset cannot re-enable the button and start a second reset.
    var resettingBaseline = false

    @ObservationIgnored private var visibleCount = 0
    @ObservationIgnored private var timer: Task<Void, Never>?

    init(store: Store?, engine: MonitorEngine?, notifier: Notifier?, provenance: ProvenanceInspector? = nil) {
        self.store = store
        self.engine = engine
        self.notifier = notifier
        self.provenance = provenance
    }

    // MARK: Refresh

    func refresh() {
        guard let store else { return }
        Task {
            let result = await Task.detached { () -> ([AppEnergyRow], [FlagRecord])? in
                do {
                    let now = Date()
                    let rows = try store.energyReport(since: now.addingTimeInterval(-3600), now: now)
                    return (Array(rows.prefix(5)), try store.flags(includeReviewed: true))
                } catch {
                    log.error("refresh failed: \(String(describing: error), privacy: .public)")
                    return nil
                }
            }.value
            guard let (rows, all) = result else { return }
            topNow = rows
            flags = all
            unreviewedCount = all.filter { !$0.reviewed }.count
            refreshGeneration &+= 1
        }
    }

    // MARK: Visibility-driven timer

    func viewAppeared() {
        visibleCount += 1
        refresh()
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled else { return }
                self?.refresh()
            }
        }
    }

    func viewDisappeared() {
        visibleCount = max(0, visibleCount - 1)
        if visibleCount == 0 {
            timer?.cancel()
            timer = nil
        }
    }

    // MARK: Actions

    func markKnown(_ flag: FlagRecord) {
        guard let store else { return }
        do {
            if let id = flag.subjectIdentityID { try store.markKnown(identityID: id) }
            if let id = flag.subjectStartupID { try store.markStartupItemKnown(id: id) }
            try store.setReviewed(flagID: flag.id)
        } catch {
            log.error("markKnown failed: \(String(describing: error), privacy: .public)")
        }
        refresh()
    }

    /// Marks a flag reviewed without marking its subject known.
    func dismiss(_ flag: FlagRecord) {
        guard let store else { return }
        Task {
            do {
                try await Task.detached { try store.setReviewed(flagID: flag.id) }.value
            } catch {
                log.error("dismiss failed: \(String(describing: error), privacy: .public)")
            }
            refresh()
        }
    }

    func reveal(path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func openDashboard(flagID: Int64? = nil, section: String? = nil) {
        selectedFlagID = flagID
        requestedSection = section ?? (flagID != nil ? "flagged" : nil)
        pendingOpenDashboard = true
        NSApp.activate()
    }
}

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
    /// Mirrors the `baselineComplete` setting; "Reset baseline" stays disabled until it is set.
    var baselineComplete = false
    /// Existing suggested project folders, while `projectRoots` has never been set; the Flagged and
    /// Settings tabs offer them in a banner. Empty when there is nothing to offer.
    var projectRootSuggestions: [String] = []

    @ObservationIgnored private var dashboardVisible = false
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
            let result = await Task.detached { () -> ([AppEnergyRow], [FlagRecord], Bool, [String])? in
                do {
                    let now = Date()
                    let rows = try store.energyReport(since: now.addingTimeInterval(-3600), now: now)
                    return (Array(rows.prefix(5)), try store.flags(includeReviewed: true),
                            try store.setting("baselineComplete") == "1",
                            try ProjectRoots.onboardingSuggestions(store: store, home: NSHomeDirectory()) ?? [])
                } catch {
                    log.error("refresh failed: \(String(describing: error), privacy: .public)")
                    return nil
                }
            }.value
            guard let (rows, all, baselineDone, suggestions) = result else { return }
            topNow = rows
            baselineComplete = baselineDone
            projectRootSuggestions = suggestions
            flags = all
            unreviewedCount = all.filter { !$0.reviewed }.count
            refreshGeneration &+= 1
        }
    }

    // MARK: Dashboard-driven timer

    /// The menu has no timer: it refreshes when it opens and whenever the engine delivers a flag.
    /// Only the dashboard refreshes every 15 s, and only while its window is on screen, driven by
    /// the window's own notifications (close, occlusion, minimise) rather than view lifecycle.
    func setDashboardVisible(_ visible: Bool) {
        guard visible != dashboardVisible else { return }
        dashboardVisible = visible
        timer?.cancel()
        timer = nil
        guard visible else { return }
        refresh()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15), tolerance: .seconds(1.5))
                guard !Task.isCancelled else { return }
                self?.refresh()
            }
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

    /// Saves the suggested folders as project folders. Returns the saved list, or nil on failure.
    @discardableResult
    func acceptProjectRootSuggestions() async -> [String]? {
        let roots = projectRootSuggestions
        guard await saveProjectRoots(roots) else { return nil }
        return roots
    }

    /// Saves "[]": an explicit choice, so the suggestions are never offered again.
    func declineProjectRootSuggestions() async {
        await saveProjectRoots([])
    }

    /// Writes the `projectRoots` setting, applies it to the engine, and refreshes.
    @discardableResult
    func saveProjectRoots(_ roots: [String]) async -> Bool {
        guard let store else { return false }
        do {
            let json = try ProjectRoots.encode(roots)
            try await Task.detached { try store.setSetting("projectRoots", json) }.value
        } catch {
            log.error("saving projectRoots failed: \(String(describing: error), privacy: .public)")
            return false
        }
        projectRootSuggestions = []
        await engine?.reloadSettings()
        refresh()
        return true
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

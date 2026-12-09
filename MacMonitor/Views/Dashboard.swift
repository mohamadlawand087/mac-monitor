import SwiftUI
import AppKit
import MacMonitorCore

enum DashboardSection: String, CaseIterable, Identifiable {
    case energy, flagged, startup, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .energy: "Energy"
        case .flagged: "Flagged"
        case .startup: "Startup items"
        case .settings: "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .energy: "bolt"
        case .flagged: "flag"
        case .startup: "power"
        case .settings: "gearshape"
        }
    }
}

/// What the Details panel describes.
enum DetailSubject: Hashable {
    case identity(Int64)
    case startup(Int64)
}

struct Dashboard: View {
    let model: AppModel
    @State private var section: DashboardSection? = .energy
    @State private var subject: DetailSubject?
    @State private var showDetails = false

    var body: some View {
        NavigationSplitView {
            List(DashboardSection.allCases, selection: $section) { s in
                Label(s.title, systemImage: s.symbol)
                    .badge(s == .flagged ? model.unreviewedCount : 0)
                    // Without this, List tags rows with their String id, which never matches the
                    // DashboardSection selection, so clicking a row selected nothing.
                    .tag(s)
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 180, max: 240)
        } detail: {
            content
                .navigationTitle((section ?? .energy).title)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            showDetails.toggle()
                        } label: {
                            Label("Details", systemImage: "sidebar.trailing")
                        }
                        .help("Show or hide the Details panel")
                    }
                }
                .inspector(isPresented: $showDetails) {
                    DetailsPanel(model: model, subject: subject, openDetails: openDetails)
                        .inspectorColumnWidth(min: 300, ideal: 380, max: 560)
                }
        }
        .frame(minWidth: 960, minHeight: 580)
        .background(WindowVisibilityObserver { model.setDashboardVisible($0) })
        .onAppear { applyRequestedSection() }
        .onChange(of: model.requestedSection) { applyRequestedSection() }
    }

    @ViewBuilder private var content: some View {
        switch section ?? .energy {
        case .energy: EnergyTab(model: model, openDetails: openDetails)
        case .flagged: FlaggedTab(model: model, openDetails: openDetails)
        case .startup: StartupTab(model: model, openDetails: openDetails)
        case .settings: SettingsTab(model: model)
        }
    }

    private func openDetails(_ s: DetailSubject) {
        subject = s
        showDetails = true
    }

    private func applyRequestedSection() {
        guard let raw = model.requestedSection else { return }
        if let s = DashboardSection(rawValue: raw) { section = s }
        model.requestedSection = nil
    }
}

/// Reports whether the hosting window is on screen: shown, not minimised, and not fully covered.
/// SwiftUI's onAppear/onDisappear don't fire reliably when a window is closed or hidden, so this
/// listens to the NSWindow itself.
struct WindowVisibilityObserver: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> ObserverView { ObserverView(onChange: onChange) }
    func updateNSView(_ view: ObserverView, context: Context) { view.onChange = onChange }
    static func dismantleNSView(_ view: ObserverView, coordinator: ()) { view.detach() }

    final class ObserverView: NSView {
        var onChange: @MainActor (Bool) -> Void
        private var tokens: [NSObjectProtocol] = []

        init(onChange: @escaping @MainActor (Bool) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeObservers()
            guard let window else {
                onChange(false)
                return
            }
            let center = NotificationCenter.default
            let recheck: [Notification.Name] = [NSWindow.didChangeOcclusionStateNotification,
                                                NSWindow.didBecomeKeyNotification,
                                                NSWindow.didMiniaturizeNotification,
                                                NSWindow.didDeminiaturizeNotification]
            for name in recheck {
                tokens.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.report() }
                })
            }
            tokens.append(center.addObserver(forName: NSWindow.willCloseNotification, object: window,
                                             queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.onChange(false)
                    // Back to menu-bar-only once the dashboard is closed.
                    NSApp.setActivationPolicy(.accessory)
                }
            })
            // A menu-bar-only (accessory) app is never made active by clicking its window, so the
            // dashboard never became key and lists ignored clicks. While the dashboard is open,
            // act as a regular app so the window can take focus.
            NSApp.setActivationPolicy(.regular)
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            report()
        }

        func detach() {
            removeObservers()
            onChange(false)
        }

        private func report() {
            guard let window else {
                onChange(false)
                return
            }
            onChange(window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible))
        }

        private func removeObservers() {
            for t in tokens { NotificationCenter.default.removeObserver(t) }
            tokens = []
        }
    }
}

/// First-run offer of the existing suggested project folders, shown until `projectRoots` is set.
/// Nothing is muted until the owner presses Add.
struct ProjectRootsBanner: View {
    let model: AppModel
    /// Called with the saved folders after Add succeeds.
    var onAdded: ([String]) -> Void = { _ in }

    var body: some View {
        if !model.projectRootSuggestions.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label {
                    Text("Found folders where you build code: \(list). Unsigned builds in project folders won't alert.")
                        .lineLimit(3)
                } icon: {
                    Image(systemName: "folder.badge.questionmark")
                }
                HStack {
                    Button("Add as project folders") {
                        Task {
                            if let saved = await model.acceptProjectRootSuggestions() { onAdded(saved) }
                        }
                    }
                    Button("Not now") {
                        Task { await model.declineProjectRootSuggestions() }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(.blue.opacity(0.1))
        }
    }

    private var list: String {
        model.projectRootSuggestions
            .map { Display.text(($0 as NSString).abbreviatingWithTildeInPath) }
            .joined(separator: ", ")
    }
}

// MARK: - Shared display helpers

/// Every string shown in the dashboard goes through here: sanitized, capped at 300 characters,
/// and "Unknown" when missing.
enum Display {
    static let unknown = "Unknown"
    static let maxLength = 300

    static func text(_ s: String?) -> String {
        guard let s, !s.isEmpty else { return unknown }
        let clean = AlertRules.sanitize(s)
        return clean.count > maxLength ? String(clean.prefix(maxLength)) + "…" : clean
    }

    static func date(_ d: Date?) -> String {
        d.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? unknown
    }

    static func relative(_ d: Date?) -> String {
        d.map { $0.formatted(.relative(presentation: .named)) } ?? unknown
    }

    static func yesNo(_ b: Bool?) -> String {
        b.map { $0 ? "Yes" : "No" } ?? unknown
    }
}

/// Signature category as a short label. Unsigned and ad-hoc are red; invalid and missing are red
/// with a warning symbol.
struct CategoryBadge: View {
    let category: SignatureCategory
    let signer: String?

    var body: some View {
        HStack(spacing: 4) {
            if warns {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            Text(label).lineLimit(1)
        }
        .foregroundStyle(isRed ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
    }

    var label: String {
        switch category {
        case .apple: "Apple"
        case .appStore: "App Store"
        // The certificate name already starts with "Developer ID Application: "; show just the company.
        case .developerID: signer.map { Display.text($0.replacingOccurrences(of: "Developer ID Application: ", with: "")) } ?? "Developer ID"
        case .adHoc: "Ad-hoc"
        case .unsigned: "Unsigned"
        case .invalid: "Invalid signature"
        case .missing: "Missing file"
        }
    }

    private var isRed: Bool {
        switch category {
        case .adHoc, .unsigned, .invalid, .missing: true
        default: false
        }
    }

    private var warns: Bool { category == .invalid || category == .missing }
}

struct DevBuildTag: View {
    var body: some View {
        Text("dev build")
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(.quaternary, in: Capsule())
            .foregroundStyle(.secondary)
            .help("Under a developer build folder: shown here, never notified")
    }
}

/// Marks programs that launchd keeps alive: quitting them only restarts them.
struct KeepsRestartingTag: View {
    var body: some View {
        Label("keeps restarting", systemImage: "arrow.clockwise")
            .labelStyle(.titleAndIcon)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(.orange.opacity(0.18), in: Capsule())
            .foregroundStyle(.orange)
            .help("A startup item keeps this running (KeepAlive). If you quit it, launchd starts it again.")
    }
}

extension DevFolderMatcher {
    /// The matcher for the saved `projectRoots` setting. Call off the main thread.
    static func fromSettings(_ store: Store) -> DevFolderMatcher {
        var roots: [String] = []
        if let json = try? store.setting("projectRoots"),
           let decoded = try? JSONDecoder().decode([String].self, from: Data(json.utf8)) {
            roots = decoded
        }
        return DevFolderMatcher(projectRoots: roots, home: NSHomeDirectory())
    }
}

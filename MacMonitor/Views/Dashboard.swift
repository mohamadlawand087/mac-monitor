import SwiftUI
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
        .onAppear {
            model.viewAppeared()
            applyRequestedSection()
        }
        .onDisappear { model.viewDisappeared() }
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
        case .developerID: signer.map { "Developer ID: " + Display.text($0) } ?? "Developer ID"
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

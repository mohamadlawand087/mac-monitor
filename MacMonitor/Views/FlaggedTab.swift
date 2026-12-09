import SwiftUI
import MacMonitorCore
import os

private let log = Logger(subsystem: "com.macmonitor.app", category: "flagged")

/// Per-flag facts that need extra store reads: the one-line origin and the path to reveal.
struct FlagInfo: Sendable {
    var origin: String?
    var revealPath: String?
}

struct FlaggedTab: View {
    let model: AppModel
    let openDetails: (DetailSubject) -> Void

    @State private var showReviewed = false
    @State private var selection: Int64?
    @State private var info: [Int64: FlagInfo] = [:]

    private var shown: [FlagRecord] {
        model.flags.filter { showReviewed || !$0.reviewed }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !model.projectRootSuggestions.isEmpty {
                ProjectRootsBanner(model: model)
                Divider()
            }
            if model.notificationsDenied {
                Label("Notifications are off — enable them in System Settings to be alerted.",
                      systemImage: "bell.slash")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(.yellow.opacity(0.15))
                Divider()
            }
            ScrollViewReader { proxy in
                List(shown, id: \.id, selection: $selection) { flag in
                    FlagRow(flag: flag, info: info[flag.id],
                            markKnown: { model.markKnown(flag) },
                            dismiss: { model.dismiss(flag) },
                            reveal: { path in model.reveal(path: path) })
                        .id(flag.id)
                }
                .overlay {
                    if shown.isEmpty {
                        ContentUnavailableView(showReviewed ? "No flags yet" : "Nothing to review",
                                               systemImage: "checkmark.shield",
                                               description: Text("New programs and startup items you haven't seen before appear here."))
                    }
                }
                .onChange(of: model.selectedFlagID, initial: true) { focusRequestedFlag(proxy) }
                .onChange(of: model.flags) { focusRequestedFlag(proxy) }
            }
        }
        .toolbar {
            ToolbarItem {
                Toggle("Show reviewed", isOn: $showReviewed)
                    .toggleStyle(.checkbox)
            }
        }
        .onChange(of: selection) { _, id in
            guard let id, let flag = model.flags.first(where: { $0.id == id }) else { return }
            if let identityID = flag.subjectIdentityID {
                openDetails(.identity(identityID))
            } else if let startupID = flag.subjectStartupID {
                openDetails(.startup(startupID))
            }
        }
        .task(id: model.refreshGeneration) { await loadInfo() }
    }

    /// Selects and scrolls to the flag a notification or the menu asked for, once it is loaded.
    private func focusRequestedFlag(_ proxy: ScrollViewProxy) {
        guard let id = model.selectedFlagID, let flag = model.flags.first(where: { $0.id == id }) else { return }
        if flag.reviewed { showReviewed = true }
        selection = id
        model.selectedFlagID = nil
        Task { @MainActor in
            withAnimation { proxy.scrollTo(id, anchor: .center) }
        }
    }

    private func loadInfo() async {
        guard let store = model.store else { return }
        let flags = model.flags
        let result = await Task.detached { () -> [Int64: FlagInfo] in
            let now = Date()
            var startups: [Int64: StartupItemRecord] = [:]
            if flags.contains(where: { $0.subjectStartupID != nil }) {
                do {
                    for s in try store.startupItems() { startups[s.id] = s }
                } catch {
                    log.error("startup items failed: \(String(describing: error), privacy: .public)")
                }
            }
            var out: [Int64: FlagInfo] = [:]
            for flag in flags {
                let startup = flag.subjectStartupID.flatMap { startups[$0] }
                let identityID = flag.subjectIdentityID ?? startup?.identityID
                var origin: String?
                var reveal = startup?.item.plistPath
                if let identityID {
                    do {
                        origin = try store.provenance(identityID: identityID).flatMap { OriginSummary.line($0, now: now) }
                        if reveal == nil, let rec = try store.identity(id: identityID) {
                            reveal = rec.identity.scriptPath ?? rec.identity.path
                        }
                    } catch {
                        log.error("flag info \(flag.id) failed: \(String(describing: error), privacy: .public)")
                    }
                }
                out[flag.id] = FlagInfo(origin: origin, revealPath: reveal)
            }
            return out
        }.value
        guard !Task.isCancelled else { return }
        info = result
    }
}

private struct FlagRow: View {
    let flag: FlagRecord
    let info: FlagInfo?
    let markKnown: () -> Void
    let dismiss: () -> Void
    let reveal: (String) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon.name)
                .font(.title3)
                .foregroundStyle(icon.color)
                .frame(width: 24)
                .help(reasonText)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(Display.text(flag.title)).font(.headline)
                    if flag.reviewed {
                        Text("Reviewed").font(.caption).foregroundStyle(.secondary)
                    }
                }
                ForEach(Array(flag.detail.split(separator: "\n").enumerated()), id: \.offset) { _, line in
                    Text(Display.text(String(line)))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                Text(info == nil ? "Origin: …" : "Origin: " + Display.text(info?.origin))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(reasonText + " · " + Display.relative(flag.createdAt))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 8)
            HStack {
                Button("Mark known", action: markKnown)
                    .help("Treat this program or startup item as known and mark the flag reviewed")
                Button("Dismiss", action: dismiss)
                    .disabled(flag.reviewed)
                    .help("Mark the flag reviewed without marking it known")
                Button {
                    if let path = info?.revealPath { reveal(path) }
                } label: {
                    Label("Reveal in Finder", systemImage: "folder")
                }
                .labelStyle(.iconOnly)
                .disabled(info?.revealPath == nil)
                .help("Reveal in Finder")
            }
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }

    private var icon: (name: String, color: Color) {
        switch flag.reason {
        case .unsignedProcess: ("exclamationmark.shield.fill", .red)
        case .newIdentity: ("app.badge", .blue)
        case .newStartupItem: ("power.circle", .orange)
        case .changedStartupItem: ("arrow.triangle.2.circlepath.circle", .orange)
        }
    }

    private var reasonText: String {
        switch flag.reason {
        case .unsignedProcess: "Unsigned or ad-hoc program"
        case .newIdentity: "New program"
        case .newStartupItem: "New startup item"
        case .changedStartupItem: "Changed startup item"
        }
    }
}

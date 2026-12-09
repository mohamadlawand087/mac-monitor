import SwiftUI
import MacMonitorCore
import os

private let log = Logger(subsystem: "com.macmonitor.app", category: "startup")

enum StartupFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case newAndChanged = "New & changed"
    case baseline = "Baseline"
    case removed = "Removed"

    var id: String { rawValue }

    func includes(_ r: StartupItemRecord) -> Bool {
        switch self {
        case .all: true
        case .newAndChanged: r.removedAt == nil && (!r.baseline || r.changedAt != nil)
        case .baseline: r.baseline
        case .removed: r.removedAt != nil
        }
    }
}

struct StartupRow: Identifiable, Sendable {
    var record: StartupItemRecord
    var id: Int64 { record.id }

    /// New (first seen after the baseline) or changed in the last 7 days. Baseline items are not
    /// "new", so their first-seen date alone does not highlight them.
    func isRecent(now: Date) -> Bool {
        let cutoff = now.addingTimeInterval(-7 * 86400)
        if let changed = record.changedAt, changed >= cutoff { return true }
        return !record.baseline && record.firstSeen >= cutoff
    }

    var status: String {
        if record.removedAt != nil { return "Removed" }
        if record.changedAt != nil { return "Changed" }
        return record.baseline ? "Baseline" : "New"
    }

    var name: String {
        record.item.label ?? (record.item.plistPath as NSString).lastPathComponent
    }

    var program: String? {
        record.item.program ?? record.item.arguments.first
    }
}

struct StartupTab: View {
    let model: AppModel
    let openDetails: (DetailSubject) -> Void

    @State private var rows: [StartupRow] = []
    @State private var loaded = false
    @State private var filter: StartupFilter = .all
    @State private var selection: StartupRow.ID?

    private var shown: [StartupRow] { rows.filter { filter.includes($0.record) } }

    var body: some View {
        let now = Date()
        Table(shown, selection: $selection) {
            TableColumn("") { row in
                if row.isRecent(now: now) {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 7))
                        .foregroundStyle(.orange)
                        .help("New or changed in the last 7 days")
                }
            }
            .width(14)
            TableColumn("Name") { row in
                Text(Display.text(row.name))
                    .fontWeight(row.isRecent(now: now) ? .semibold : .regular)
                    .lineLimit(1)
            }
            TableColumn("Program") { row in
                Text(Display.text(row.program))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
            }
            TableColumn("Status") { row in
                Text(row.status)
                    .foregroundStyle(row.record.removedAt != nil ? .secondary : .primary)
            }
            .width(min: 60, ideal: 80, max: 110)
            TableColumn("First seen") { row in
                Text(Display.relative(row.record.firstSeen)).foregroundStyle(.secondary)
            }
            .width(min: 80, ideal: 110, max: 160)
            TableColumn("Changed") { row in
                Text(row.record.changedAt.map { Display.relative($0) } ?? "—").foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 100, max: 160)
        }
        .overlay {
            if shown.isEmpty {
                ContentUnavailableView(loaded ? "No startup items match" : "Loading…", systemImage: "power")
            }
        }
        .toolbar {
            ToolbarItem {
                Picker("Filter", selection: $filter) {
                    ForEach(StartupFilter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
            }
        }
        .onChange(of: selection) { _, id in
            guard let id else { return }
            openDetails(.startup(id))
        }
        .task(id: model.refreshGeneration) { await load() }
    }

    private func load() async {
        guard let store = model.store else { return }
        let result = await Task.detached { () -> [StartupRow]? in
            do {
                return try store.startupItems().map { StartupRow(record: $0) }
            } catch {
                log.error("startup items failed: \(String(describing: error), privacy: .public)")
                return nil
            }
        }.value
        guard let result, !Task.isCancelled else { return }
        rows = result.sorted { a, b in
            let ra = a.isRecent(now: Date()), rb = b.isRecent(now: Date())
            if ra != rb { return ra }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        loaded = true
    }
}

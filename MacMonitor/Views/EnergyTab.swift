import SwiftUI
import MacMonitorCore
import os

private let log = Logger(subsystem: "com.macmonitor.app", category: "energy")

enum EnergyRange: String, CaseIterable, Identifiable {
    case hour = "1h", day = "24h", week = "7d"

    var id: String { rawValue }

    var seconds: TimeInterval {
        switch self {
        case .hour: 3600
        case .day: 86400
        case .week: 7 * 86400
        }
    }
}

/// One row of the energy table: an app group, or (as a child) one of its member identities.
struct EnergyNode: Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var share: Double
    var category: SignatureCategory
    var signer: String?
    var firstSeen: Date
    var isDevBuild: Bool
    /// The identity the Details panel opens for this row (a group opens its main executable).
    var identityID: Int64
    var children: [EnergyNode]?
}

enum EnergyNodes {
    /// Builds table rows from the store report. Groups with more than one member get children.
    static func build(_ rows: [AppEnergyRow], matcher: DevFolderMatcher) -> [EnergyNode] {
        let grand = rows.reduce(0) { $0 + $1.total }
        return rows.compactMap { row -> EnergyNode? in
            guard let main = representative(row) else { return nil }
            let groupKey = row.appBundlePath ?? main.identity.identity.key
            let members = row.members.map { m -> EnergyNode in
                let id = m.identity.identity
                return EnergyNode(id: "m:\(groupKey):\(m.identity.id)", name: id.displayName,
                                  share: grand > 0 ? m.total / grand : 0, category: id.category,
                                  signer: id.signer, firstSeen: m.identity.firstSeen,
                                  isDevBuild: matcher.isDevBuild(id.scriptPath ?? id.path),
                                  identityID: m.identity.id, children: nil)
            }
            let mainIdentity = main.identity.identity
            return EnergyNode(id: "g:\(groupKey)", name: row.groupName, share: row.share,
                              category: mainIdentity.category, signer: mainIdentity.signer,
                              firstSeen: row.members.map(\.identity.firstSeen).min() ?? main.identity.firstSeen,
                              isDevBuild: members.contains(where: \.isDevBuild),
                              identityID: main.identity.id,
                              children: members.count > 1 ? members : nil)
        }
    }

    /// The app's own executable (directly in `Contents/MacOS`) when present, else the top member.
    private static func representative(_ row: AppEnergyRow) -> MemberEnergy? {
        if let bundle = row.appBundlePath,
           let main = row.members.first(where: {
               ($0.identity.identity.path as NSString).deletingLastPathComponent == bundle + "/Contents/MacOS"
           }) {
            return main
        }
        return row.members.first
    }
}

struct EnergyTab: View {
    let model: AppModel
    let openDetails: (DetailSubject) -> Void

    @State private var range: EnergyRange = .hour
    @State private var nodes: [EnergyNode] = []
    @State private var loaded = false
    @State private var selection: EnergyNode.ID?

    private struct LoadKey: Hashable {
        var range: EnergyRange
        var generation: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Range", selection: $range) {
                ForEach(EnergyRange.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 240)

            if nodes.isEmpty {
                ContentUnavailableView(loaded ? "No energy data for this range yet" : "Collecting data…",
                                       systemImage: "bolt.slash",
                                       description: Text("Energy is sampled every 60 s on power and 120 s on battery."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                chart
                table
            }
        }
        .padding()
        .task(id: LoadKey(range: range, generation: model.refreshGeneration)) { await load() }
    }

    /// Top 10 as plain rows: name, bar, percentage. Each row is keyed by the node id, so two apps
    /// with the same name never merge, and the label always sits beside its own bar.
    private var chart: some View {
        let top = Array(nodes.prefix(10))
        let maxShare = max(top.map(\.share).max() ?? 0, 0.0001)
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(top) { node in
                HStack(spacing: 8) {
                    Text(Display.text(node.name))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(width: 220, alignment: .leading)
                    GeometryReader { geo in
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.accentColor.gradient)
                            .frame(width: max(2, geo.size.width * node.share / maxShare))
                    }
                    .frame(height: 12)
                    Text(node.share, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }
                .font(.callout)
            }
        }
    }

    private var table: some View {
        Table(nodes, children: \.children, selection: $selection) {
            TableColumn("Name") { node in
                HStack(spacing: 6) {
                    Text(Display.text(node.name)).lineLimit(1)
                    if node.isDevBuild { DevBuildTag() }
                }
            }
            TableColumn("Share") { node in
                Text(node.share, format: .percent.precision(.fractionLength(1)))
                    .monospacedDigit()
            }
            .width(min: 50, ideal: 64, max: 90)
            TableColumn("Signer") { node in
                CategoryBadge(category: node.category, signer: node.signer)
            }
            TableColumn("First seen") { node in
                Text(Display.relative(node.firstSeen)).foregroundStyle(.secondary)
            }
            .width(min: 80, ideal: 110, max: 160)
        }
        .onChange(of: selection) { _, id in
            guard let id, let node = find(id, in: nodes) else { return }
            openDetails(.identity(node.identityID))
        }
    }

    private func find(_ id: EnergyNode.ID, in list: [EnergyNode]) -> EnergyNode? {
        for n in list {
            if n.id == id { return n }
            if let hit = n.children.flatMap({ find(id, in: $0) }) { return hit }
        }
        return nil
    }

    private func load() async {
        guard let store = model.store else { return }
        let seconds = range.seconds
        let result = await Task.detached { () -> [EnergyNode]? in
            do {
                let now = Date()
                let rows = try store.energyReport(since: now.addingTimeInterval(-seconds), now: now)
                return EnergyNodes.build(rows, matcher: .fromSettings(store))
            } catch {
                log.error("energy report failed: \(String(describing: error), privacy: .public)")
                return nil
            }
        }.value
        guard let result, !Task.isCancelled else { return }
        nodes = result
        loaded = true
    }
}

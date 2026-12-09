import Foundation

public enum OriginSummary {
    /// One-line answer to "where did this come from?". First match wins: download, Homebrew,
    /// App Store, macOS, parent chain. Nil when nothing is known. The line is sanitized.
    /// A download with neither agent nor host (how Homebrew casks are quarantined) yields to Homebrew.
    public static func line(_ p: CapturedProvenance, now: Date) -> String? {
        let raw: String
        let downloadHost = p.quarantine.flatMap { q in
            host(q.originURL) ?? host(q.dataURL) ?? p.whereFroms.lazy.compactMap(host).first
        }
        if let q = p.quarantine, q.agent != nil || downloadHost != nil || p.homebrew == nil {
            var s = "Downloaded"
            if let agent = q.agent { s += " by " + agent }
            if let downloadHost { s += " from " + downloadHost }
            if let date = q.date { s += " · " + relative(from: date, to: now) }
            raw = s
        } else if let h = p.homebrew {
            raw = "Installed by Homebrew (\(h.name) \(h.version))"
        } else if p.appStore {
            raw = "From the Mac App Store"
        } else if p.onSealedSystemVolume {
            raw = "Part of macOS"
        } else if !p.parentChain.isEmpty {
            raw = "Started by " + p.parentChain.prefix(3).reversed().map(\.name).joined(separator: " → ")
        } else {
            return nil
        }
        return AlertRules.sanitize(raw)
    }

    static func host(_ url: String?) -> String? {
        guard let url, var h = URL(string: url)?.host, !h.isEmpty else { return nil }
        if h.lowercased().hasPrefix("www.") { h.removeFirst(4) }
        return h.isEmpty ? nil : h
    }

    /// Whole units: "just now" under a minute (or in the future), then minutes, hours, days.
    static func relative(from date: Date, to now: Date) -> String {
        let s = now.timeIntervalSince(date)
        if s < 60 { return "just now" }
        if s < 3600 { return "\(Int(s / 60))m ago" }
        if s < 86400 { return "\(Int(s / 3600))h ago" }
        return "\(Int(s / 86400))d ago"
    }
}

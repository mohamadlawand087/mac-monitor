import Foundation

public struct AlertDecision: Equatable, Sendable {
    public var reason: FlagReason
    public var title: String
    public var detail: String

    public init(reason: FlagReason, title: String, detail: String) {
        self.reason = reason
        self.title = title
        self.detail = detail
    }
}

public struct AlertRules: Sendable {
    private let devFolders: DevFolderMatcher

    public init(devFolders: DevFolderMatcher) {
        self.devFolders = devFolders
    }

    /// Replaces control characters and invisible/bidi formatting scalars with "?" so attacker-controlled
    /// names and paths cannot fake extra lines or reorder text in a notification.
    public static func sanitize(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            switch u.value {
            case 0x2028, 0x2029, 0x202A...0x202E, 0x2066...0x2069, 0x200E, 0x200F:
                out.append("?")
            default:
                out.append(u.properties.generalCategory == .control ? "?" : u)
            }
        }
        return String(out)
    }

    public func evaluate(process record: IdentityRecord, baselineComplete: Bool) -> AlertDecision? {
        guard baselineComplete, !record.known else { return nil }
        let identity = record.identity
        let category = identity.category
        let shownPath = identity.scriptPath ?? identity.path
        let detail = Self.sanitize(identity.displayName) + "\n" + Self.sanitize(shownPath)

        switch category {
        case .adHoc, .unsigned:
            if devFolders.isDevBuild(shownPath) { return nil }
            return AlertDecision(reason: .unsignedProcess, title: Self.sanitize("Unsigned program running"), detail: detail)
        case .invalid, .missing:
            return AlertDecision(reason: .unsignedProcess, title: Self.sanitize("Unsigned program running"), detail: detail)
        case .apple:
            return nil
        case .appStore, .developerID:
            guard record.isNew else { return nil }
            return AlertDecision(reason: .newIdentity, title: Self.sanitize("New program seen"), detail: detail)
        }
    }

    public func evaluate(startup item: StartupItem, change: StartupChange, known: Bool, baselineComplete: Bool) -> AlertDecision? {
        guard baselineComplete else { return nil }
        let detail = Self.sanitize(item.plistPath) + "\n" + Self.sanitize(item.program ?? "(unreadable)")
        switch change {
        case .new:
            return AlertDecision(reason: .newStartupItem, title: Self.sanitize("New startup item"), detail: detail)
        case .changed:
            return AlertDecision(reason: .changedStartupItem, title: Self.sanitize("Startup item changed"), detail: detail)
        case .unchanged:
            return nil
        }
    }
}

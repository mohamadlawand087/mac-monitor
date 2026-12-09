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

    public func evaluate(process record: IdentityRecord, baselineComplete: Bool) -> AlertDecision? {
        guard baselineComplete, !record.known else { return nil }
        let identity = record.identity
        let category = identity.category
        let shownPath = identity.scriptPath ?? identity.path
        let detail = identity.displayName + "\n" + shownPath

        switch category {
        case .adHoc, .unsigned:
            if devFolders.isDevBuild(shownPath) { return nil }
            return AlertDecision(reason: .unsignedProcess, title: "Unsigned program running", detail: detail)
        case .invalid, .missing:
            return AlertDecision(reason: .unsignedProcess, title: "Unsigned program running", detail: detail)
        case .apple:
            return nil
        case .appStore, .developerID:
            guard record.isNew else { return nil }
            return AlertDecision(reason: .newIdentity, title: "New program seen", detail: detail)
        }
    }

    public func evaluate(startup item: StartupItem, change: StartupChange, known: Bool, baselineComplete: Bool) -> AlertDecision? {
        guard baselineComplete else { return nil }
        let detail = item.plistPath + "\n" + (item.program ?? "(unreadable)")
        switch change {
        case .new:
            return AlertDecision(reason: .newStartupItem, title: "New startup item", detail: detail)
        case .changed:
            return AlertDecision(reason: .changedStartupItem, title: "Startup item changed", detail: detail)
        case .unchanged:
            return nil
        }
    }
}

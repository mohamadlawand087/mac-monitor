import Foundation

/// The `com.apple.quarantine` xattr, plus the URLs from the LaunchServices quarantine database.
public struct QuarantineInfo: Sendable, Codable, Equatable {
    public var agent: String?
    public var date: Date?
    public var eventID: String?
    public var dataURL: String?
    public var originURL: String?

    public init(agent: String?, date: Date?, eventID: String?, dataURL: String?, originURL: String?) {
        self.agent = agent
        self.date = date
        self.eventID = eventID
        self.dataURL = dataURL
        self.originURL = originURL
    }
}

public struct HomebrewInfo: Sendable, Codable, Equatable {
    public var name: String
    public var version: String
    /// "formula" or "cask".
    public var kind: String
    public var installedAt: Date?

    public init(name: String, version: String, kind: String, installedAt: Date?) {
        self.name = name
        self.version = version
        self.kind = kind
        self.installedAt = installedAt
    }
}

public struct ParentLink: Sendable, Codable, Equatable {
    public var pid: Int32
    public var path: String?
    public var name: String

    public init(pid: Int32, path: String?, name: String) {
        self.pid = pid
        self.path = path
        self.name = name
    }
}

/// Clues that can vanish, captured once when an identity is first seen.
public struct CapturedProvenance: Sendable, Codable, Equatable {
    public var capturedAt: Date
    /// Immediate parent first.
    public var parentChain: [ParentLink]
    public var quarantine: QuarantineInfo?
    public var whereFroms: [String]
    public var hasProvenanceXattr: Bool
    public var homebrew: HomebrewInfo?
    public var fileCreated: Date?
    public var fileModified: Date?
    public var onSealedSystemVolume: Bool
    public var appStore: Bool

    public init(capturedAt: Date, parentChain: [ParentLink], quarantine: QuarantineInfo?, whereFroms: [String],
                hasProvenanceXattr: Bool, homebrew: HomebrewInfo?, fileCreated: Date?, fileModified: Date?,
                onSealedSystemVolume: Bool, appStore: Bool) {
        self.capturedAt = capturedAt
        self.parentChain = parentChain
        self.quarantine = quarantine
        self.whereFroms = whereFroms
        self.hasProvenanceXattr = hasProvenanceXattr
        self.homebrew = homebrew
        self.fileCreated = fileCreated
        self.fileModified = fileModified
        self.onSealedSystemVolume = onSealedSystemVolume
        self.appStore = appStore
    }
}

public struct PackageReceipt: Sendable, Codable, Equatable {
    public var id: String
    public var version: String?
    public var installDate: Date?

    public init(id: String, version: String?, installDate: Date?) {
        self.id = id
        self.version = version
        self.installDate = installDate
    }
}

/// Facts computed only when the Details panel opens.
public struct OnDemandProvenance: Sendable, Codable, Equatable {
    public var packageReceipt: PackageReceipt?
    public var notarized: Bool?
    public var bundleID: String?
    public var bundleVersion: String?

    public init(packageReceipt: PackageReceipt?, notarized: Bool?, bundleID: String?, bundleVersion: String?) {
        self.packageReceipt = packageReceipt
        self.notarized = notarized
        self.bundleID = bundleID
        self.bundleVersion = bundleVersion
    }
}

public protocol ProvenanceSource: Sendable {
    /// Cheap and local (xattrs, stat, parent walk); safe to call inside an engine tick.
    func capture(path: String, pid: Int32?, now: Date) -> CapturedProvenance
    /// May run `pkgutil` and validate a code signature; never call from the engine.
    func onDemand(path: String) -> OnDemandProvenance
}

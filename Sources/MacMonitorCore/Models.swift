import Foundation

public enum SignatureCategory: String, Sendable, Codable, Hashable {
    case apple, appStore, developerID, adHoc, unsigned, invalid, missing

    public var isTrustedSigner: Bool {
        switch self {
        case .apple, .appStore, .developerID: return true
        default: return false
        }
    }
}

public enum IdentityKind: String, Sendable, Codable, Hashable {
    case signed, fileHash, script, pathOnly
}

public struct Identity: Sendable, Codable, Hashable {
    public var key: String
    public var kind: IdentityKind
    public var displayName: String
    public var path: String
    public var scriptPath: String?
    public var category: SignatureCategory
    public var teamID: String?
    public var signer: String?
    public var appBundlePath: String?

    public init(key: String, kind: IdentityKind, displayName: String, path: String,
                scriptPath: String? = nil, category: SignatureCategory,
                teamID: String? = nil, signer: String? = nil, appBundlePath: String? = nil) {
        self.key = key
        self.kind = kind
        self.displayName = displayName
        self.path = path
        self.scriptPath = scriptPath
        self.category = category
        self.teamID = teamID
        self.signer = signer
        self.appBundlePath = appBundlePath
    }
}

public struct EnergyReading: Sendable, Codable, Hashable {
    public var pid: Int32
    public var billedEnergy: UInt64
    public var cpuTimeNs: UInt64
    public var wakeups: UInt64

    public init(pid: Int32, billedEnergy: UInt64, cpuTimeNs: UInt64, wakeups: UInt64) {
        self.pid = pid
        self.billedEnergy = billedEnergy
        self.cpuTimeNs = cpuTimeNs
        self.wakeups = wakeups
    }
}

public struct StartupItem: Sendable, Codable, Hashable {
    public var plistPath: String
    public var label: String?
    public var program: String?
    public var arguments: [String]
    public var runAtLoad: Bool
    public var keepAlive: Bool
    public var contentHash: String

    public init(plistPath: String, label: String?, program: String?, arguments: [String],
                runAtLoad: Bool, keepAlive: Bool, contentHash: String) {
        self.plistPath = plistPath
        self.label = label
        self.program = program
        self.arguments = arguments
        self.runAtLoad = runAtLoad
        self.keepAlive = keepAlive
        self.contentHash = contentHash
    }
}

public enum FlagReason: String, Sendable, Codable, Hashable {
    case unsignedProcess, newIdentity, newStartupItem, changedStartupItem
}

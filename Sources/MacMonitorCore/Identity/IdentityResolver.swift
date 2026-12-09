import Foundation
import CryptoKit

public struct SignatureInfo: Sendable, Equatable {
    public var category: SignatureCategory
    public var teamID: String?
    public var signingIdentifier: String?
    public var signerName: String?

    public init(category: SignatureCategory, teamID: String? = nil,
                signingIdentifier: String? = nil, signerName: String? = nil) {
        self.category = category
        self.teamID = teamID
        self.signingIdentifier = signingIdentifier
        self.signerName = signerName
    }
}

public struct IdentityResolver: Sendable {
    private let signature: @Sendable (String) -> SignatureInfo
    private let fileHash: @Sendable (String) -> String?

    public init(signature: @escaping @Sendable (String) -> SignatureInfo,
                fileHash: @escaping @Sendable (String) -> String?) {
        self.signature = signature
        self.fileHash = fileHash
    }

    public static let interpreterNames: Set<String> = [
        "sh", "bash", "zsh", "dash", "ksh", "tcsh", "csh", "fish",
        "python", "python3", "python2", "ruby", "perl", "node", "osascript",
        "php", "lua", "deno", "bun",
    ]

    /// True for names in `interpreterNames` and versioned pythons like `python3.12`.
    public static func isInterpreter(_ name: String) -> Bool {
        interpreterNames.contains(name)
            || name.range(of: #"^python3\.\d+$"#, options: .regularExpression) != nil
    }

    /// Outermost `*.app` ancestor of `path`, if any.
    public static func appBundle(for path: String) -> String? {
        let comps = path.split(separator: "/", omittingEmptySubsequences: true)
        guard let idx = comps.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return "/" + comps[...idx].joined(separator: "/")
    }

    private static let systemPrefixes = ["/System/", "/usr/", "/bin/", "/sbin/", "/Library/Apple/"]

    private static func sha256(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func resolve(path: String, arguments: [String]) -> Identity {
        let base = (path as NSString).lastPathComponent
        let bundle = Self.appBundle(for: path)
        let sig = signature(path)

        if Self.isInterpreter(base) {
            let rest = Array(arguments.dropFirst())
            if let ci = rest.firstIndex(where: { $0 == "-c" || $0 == "-e" }) {
                let command = ci + 1 < rest.count ? rest[ci + 1] : ""
                return Identity(
                    key: "script:" + path + ":inline:" + Self.sha256(command),
                    kind: .script,
                    displayName: "\(base) -c \(command.prefix(60))",
                    path: path, scriptPath: nil, category: sig.category,
                    teamID: sig.teamID, signer: sig.signerName, appBundlePath: bundle)
            }
            if let script = rest.first(where: { !$0.hasPrefix("-") }) {
                let ssig = signature(script)
                let category: SignatureCategory
                switch ssig.category {
                case .unsigned, .missing, .invalid:
                    category = Self.systemPrefixes.contains(where: { script.hasPrefix($0) }) ? .apple : .unsigned
                default:
                    category = ssig.category
                }
                return Identity(
                    key: "script:" + path + ":" + script,
                    kind: .script,
                    displayName: "\(base) \((script as NSString).lastPathComponent)",
                    path: path, scriptPath: script, category: category,
                    teamID: ssig.teamID, signer: ssig.signerName, appBundlePath: bundle)
            }
        }

        let display = bundle.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension } ?? base

        if sig.category.isTrustedSigner, let sid = sig.signingIdentifier {
            return Identity(key: "signed:" + (sig.teamID ?? "apple") + ":" + sid,
                            kind: .signed, displayName: display, path: path,
                            category: sig.category, teamID: sig.teamID,
                            signer: sig.signerName, appBundlePath: bundle)
        }
        if let h = fileHash(path) {
            return Identity(key: "hash:" + path + ":" + h, kind: .fileHash,
                            displayName: display, path: path, category: sig.category,
                            teamID: sig.teamID, signer: sig.signerName, appBundlePath: bundle)
        }
        return Identity(key: "path:" + path, kind: .pathOnly, displayName: display,
                        path: path, category: .missing, appBundlePath: bundle)
    }
}

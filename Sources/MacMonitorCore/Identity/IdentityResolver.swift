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

    private static func isSystemLocation(_ canonical: String) -> Bool {
        guard canonical.hasPrefix("/") else { return false }
        if canonical.hasPrefix("/usr/local/") { return false }
        return ["/System/", "/bin/", "/sbin/", "/usr/", "/Library/Apple/"].contains { canonical.hasPrefix($0) }
    }

    private static func canonicalize(_ path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        let std = (path as NSString).standardizingPath
        return URL(fileURLWithPath: std).resolvingSymlinksInPath().path
    }

    private static func sha256(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "tcsh", "csh", "fish"]
    private static let eFlag: Set<String> = ["ruby", "perl", "node", "deno", "bun", "lua", "osascript"]
    private static func valueOptions(_ base: String) -> Set<String> {
        if base.hasPrefix("python") { return ["-W", "-X", "-Q"] }
        switch base {
        case "ruby": return ["-I", "-r", "-C"]
        case "perl": return ["-I", "-M", "-m"]
        case "node": return ["-r", "--require", "--import"]
        case "osascript": return ["-l"]
        default: return []
        }
    }

    private enum Invocation { case inline(String), module(String), script(String), none }

    private static func parseInvocation(base: String, rest: [String]) -> Invocation {
        let valueOpts = valueOptions(base)
        var i = 0
        while i < rest.count {
            let t = rest[i]
            if !t.hasPrefix("-") || t == "-" { return .script(t) }
            if shells.contains(base) {
                if !t.hasPrefix("--"), t.dropFirst().contains("c") {
                    return .inline(i + 1 < rest.count ? rest[i + 1] : "")
                }
            } else if base.hasPrefix("python") {
                if t == "-c" { return .inline(i + 1 < rest.count ? rest[i + 1] : "") }
                if t == "-m" { return i + 1 < rest.count ? .module(rest[i + 1]) : .none }
            } else if base == "php" {
                if t == "-r" { return .inline(i + 1 < rest.count ? rest[i + 1] : "") }
            } else if eFlag.contains(base), t == "-e" {
                return .inline(i + 1 < rest.count ? rest[i + 1] : "")
            }
            i += valueOpts.contains(t) ? 2 : 1
        }
        return .none
    }

    public func resolve(path: String, arguments: [String]) -> Identity {
        let base = (path as NSString).lastPathComponent
        let bundle = Self.appBundle(for: path)
        let sig = signature(path)

        if Self.isInterpreter(base) {
            switch Self.parseInvocation(base: base, rest: Array(arguments.dropFirst())) {
            case .inline(let command):
                let flag = Self.shells.contains(base) ? "-c" : (base.hasPrefix("python") ? "-c" : (base == "php" ? "-r" : "-e"))
                return Identity(
                    key: "script:" + path + ":inline:" + Self.sha256(command),
                    kind: .script,
                    displayName: "\(base) \(flag) \(command.prefix(60))",
                    path: path, scriptPath: nil, category: sig.category,
                    teamID: sig.teamID, signer: sig.signerName, appBundlePath: bundle)
            case .module(let mod):
                return Identity(
                    key: "script:" + path + ":module:" + mod, kind: .script,
                    displayName: "\(base) -m \(mod)", path: path, scriptPath: nil,
                    category: .unsigned, appBundlePath: bundle)
            case .script(let raw):
                let script = Self.canonicalize(raw)
                let ssig = signature(script)
                let category: SignatureCategory
                if ssig.category.isTrustedSigner || ssig.category == .invalid || ssig.category == .missing {
                    category = ssig.category
                } else {
                    category = Self.isSystemLocation(script) ? .apple : .unsigned
                }
                var key = "script:" + path + ":" + script
                if let h = fileHash(script) { key += ":" + h }
                return Identity(
                    key: key, kind: .script,
                    displayName: "\(base) \((script as NSString).lastPathComponent)",
                    path: path, scriptPath: script, category: category,
                    teamID: ssig.teamID, signer: ssig.signerName, appBundlePath: bundle)
            case .none:
                break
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

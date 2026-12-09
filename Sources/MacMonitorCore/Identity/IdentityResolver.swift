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
    private let isSealedSystemFile: @Sendable (String) -> Bool

    public init(signature: @escaping @Sendable (String) -> SignatureInfo,
                fileHash: @escaping @Sendable (String) -> String?,
                isSealedSystemFile: @escaping @Sendable (String) -> Bool = IdentityResolver.defaultIsSealedSystemFile) {
        self.signature = signature
        self.fileHash = fileHash
        self.isSealedSystemFile = isSealedSystemFile
    }

    /// True when `path` lives on the sealed, read-only system volume mounted at "/".
    /// /usr/local, /System/Volumes/Data and Homebrew all live on the writable Data volume.
    @Sendable public static func defaultIsSealedSystemFile(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        var st = statfs()
        guard statfs(path, &st) == 0 else { return false }
        let mnt = withUnsafePointer(to: &st.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return mnt == "/" && (st.f_flags & UInt32(MNT_RDONLY)) != 0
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
    private static let shellValueOptions: Set<String> = ["-o", "-O", "+o", "+O"]
    /// Shell rc-file options. A later script, -c or -s wins; the rc file is the identity only for an
    /// interactive shell (nothing else follows) and is then forced .unsigned, since it can source anything.
    private static let shellScriptOptions: Set<String> = ["--rcfile", "--init-file"]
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

    private enum Invocation { case inline(String, flag: String), module(String), script(String), rcfile(String), failClosed, none }

    /// Value of a flag given either attached (`-cCODE`) or separate (`-c CODE`).
    private static func flagValue(_ t: String, flag: String, rest: [String], at i: Int) -> String? {
        if t == flag { return i + 1 < rest.count ? rest[i + 1] : "" }
        if t.hasPrefix(flag), !t.hasPrefix("--") { return String(t.dropFirst(flag.count)) }
        return nil
    }

    private static func parseInvocation(base: String, rest: [String]) -> Invocation {
        let isShell = shells.contains(base)
        let isPython = base.hasPrefix("python")
        let valueOpts = isShell ? shellValueOptions : valueOptions(base)
        var rcfile: String?
        var i = 0
        while i < rest.count {
            let t = rest[i]
            let isOption = (t.hasPrefix("-") || (isShell && t.hasPrefix("+"))) && t != "-"
            if !isOption { return .script(t) }
            if isShell {
                if !valueOpts.contains(t), !t.hasPrefix("--"), !t.hasPrefix("+"), t.dropFirst().contains("c") {
                    return .inline(i + 1 < rest.count ? rest[i + 1] : "", flag: "-c")
                }
                if shellScriptOptions.contains(t) {
                    guard i + 1 < rest.count else { return .failClosed }
                    rcfile = rest[i + 1]
                    i += 2
                    continue
                }
                // -s (alone or clustered without c) reads code from stdin: unknowable, fail closed.
                if !valueOpts.contains(t), !t.hasPrefix("--"), !t.hasPrefix("+"), t.dropFirst().contains("s") {
                    return .failClosed
                }
            } else if isPython {
                if let v = flagValue(t, flag: "-c", rest: rest, at: i) { return .inline(v, flag: "-c") }
                if let v = flagValue(t, flag: "-m", rest: rest, at: i) { return .module(v) }
            } else if base == "php" {
                if let v = flagValue(t, flag: "-r", rest: rest, at: i) { return .inline(v, flag: "-r") }
            } else {
                if eFlag.contains(base), let v = flagValue(t, flag: "-e", rest: rest, at: i) {
                    return .inline(v, flag: "-e")
                }
                if base == "node" {
                    if t == "--eval" || t == "--print" || t == "-p" {
                        return .inline(i + 1 < rest.count ? rest[i + 1] : "", flag: "-e")
                    }
                    if t.hasPrefix("--eval=") { return .inline(String(t.dropFirst(7)), flag: "-e") }
                    if t.hasPrefix("--print=") { return .inline(String(t.dropFirst(8)), flag: "-e") }
                }
            }
            i += valueOpts.contains(t) ? 2 : 1
        }
        // Only options, nothing recognised. Shells and REPLs keep the interpreter identity;
        // other interpreters fail closed so unknown flags cannot launder a trusted identity.
        if let rc = rcfile { return .rcfile(rc) }
        if isShell || rest.isEmpty { return .none }
        return .failClosed
    }

    public func resolve(path: String, arguments: [String]) -> Identity {
        let base = (path as NSString).lastPathComponent
        let bundle = Self.appBundle(for: path)
        let sig = signature(path)

        if Self.isInterpreter(base) {
            let rest = Array(arguments.dropFirst())
            let invocation = Self.parseInvocation(base: base, rest: rest)
            // The binary actually executing is `path`: an untrusted one must not launder a trusted
            // script identity. invalid/missing propagate; any other untrusted category floors to .unsigned.
            let floor: (SignatureCategory) -> SignatureCategory = { cat in
                if sig.category.isTrustedSigner { return cat }
                if sig.category == .invalid || sig.category == .missing { return sig.category }
                return cat.isTrustedSigner ? .unsigned : cat
            }
            switch invocation {
            case .inline(let command, let flag):
                let category = floor(sig.category)
                // An Apple interpreter's inline commands share one identity: keying each command
                // separately would mint a new identity (and a row, and a provenance capture) for every
                // `sh -c` a build tool or app spawns, and Apple identities never alert anyway. Every other
                // interpreter stays per command: a new Developer ID or App Store identity alerts, so
                // collapsing those would let every payload after the first run silently.
                if category == .apple {
                    return Identity(
                        key: "script:" + path + ":inline", kind: .script,
                        displayName: "\(base) (inline command)",
                        path: path, scriptPath: nil, category: category,
                        teamID: sig.teamID, signer: sig.signerName, appBundlePath: bundle)
                }
                return Identity(
                    key: "script:" + path + ":inline:" + Self.sha256(command),
                    kind: .script,
                    displayName: "\(base) \(flag) \(command.prefix(60))",
                    path: path, scriptPath: nil, category: category,
                    teamID: sig.teamID, signer: sig.signerName, appBundlePath: bundle)
            case .module(let mod):
                // Residual risk accepted: no cwd/PYTHONPATH available, so a shadowing module shares this key.
                return Identity(
                    key: "script:" + path + ":module:" + mod, kind: .script,
                    displayName: "\(base) -m \(mod)", path: path, scriptPath: nil,
                    category: floor(.unsigned), appBundlePath: bundle)
            case .failClosed:
                return Identity(
                    key: "script:" + path + ":argv:" + Self.sha256(rest.joined(separator: "\u{0}")),
                    kind: .script,
                    displayName: "\(base) \(rest.joined(separator: " ").prefix(60))",
                    path: path, scriptPath: nil, category: floor(.unsigned), appBundlePath: bundle)
            case .script(let raw), .rcfile(let raw):
                // Relative paths would resolve against the monitor's cwd, not the target's: never probe them.
                guard raw.hasPrefix("/") else {
                    return Identity(
                        key: "script:" + path + ":" + raw, kind: .script,
                        displayName: "\(base) \((raw as NSString).lastPathComponent)",
                        path: path, scriptPath: raw, category: floor(.unsigned), appBundlePath: bundle)
                }
                let script = Self.canonicalize(raw)
                let ssig = signature(script)
                var category: SignatureCategory
                if ssig.category.isTrustedSigner || ssig.category == .invalid || ssig.category == .missing {
                    category = ssig.category
                } else {
                    category = isSealedSystemFile(script) ? .apple : .unsigned
                }
                if case .rcfile = invocation { category = .unsigned }
                var key = "script:" + path + ":" + script
                if let h = fileHash(script) { key += ":" + h }
                return Identity(
                    key: key, kind: .script,
                    displayName: "\(base) \((script as NSString).lastPathComponent)",
                    path: path, scriptPath: script, category: floor(category),
                    teamID: ssig.teamID, signer: ssig.signerName, appBundlePath: bundle)
            case .none:
                break
            }
        }

        var display = bundle.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension } ?? base
        // Some tools install each release as a file named after its version (e.g. ".../versions/2.1.337").
        // A bare version number tells the owner nothing, so name it from the signing identifier instead.
        // Only for trusted signers: an ad-hoc or unsigned binary can claim any identifier.
        if bundle == nil, sig.category.isTrustedSigner, base.first?.isNumber == true, base.allSatisfy({ $0.isNumber || $0 == "." }),
           let sid = sig.signingIdentifier, let last = sid.split(separator: ".").last, !last.isEmpty {
            display = String(last)
        }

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

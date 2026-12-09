import Foundation
import Testing
@testable import MacMonitorCore

@Suite struct IdentityResolverTests {
    func resolver(_ sig: @escaping @Sendable (String) -> SignatureInfo,
                  hash: @escaping @Sendable (String) -> String? = { _ in nil },
                  sealed: @escaping @Sendable (String) -> Bool = { _ in false }) -> IdentityResolver {
        IdentityResolver(signature: sig, fileHash: hash, isSealedSystemFile: sealed)
    }

    @Test func versionNamedBinaryShowsSigningIdentifier() {
        let r = resolver { _ in SignatureInfo(category: .developerID, teamID: "Q6L2SF6YDW",
                                              signingIdentifier: "com.anthropic.claude-code", signerName: "X") }
        let id = r.resolve(path: "/Users/u/.local/share/claude/versions/2.1.337", arguments: ["claude"])
        #expect(id.displayName == "claude-code")
        let normal = r.resolve(path: "/usr/local/bin/tool", arguments: ["tool"])
        #expect(normal.displayName == "tool")
    }

    @Test func untrustedVersionNamedBinaryKeepsFileName() {
        let r = resolver({ _ in SignatureInfo(category: .adHoc, teamID: nil, signingIdentifier: "com.apple.Safari", signerName: nil) },
                         hash: { _ in "h" })
        #expect(r.resolve(path: "/tmp/1.0", arguments: ["x"]).displayName == "1.0")
    }

    @Test func developerIDKeyedBySignerNotPath() {
        let r = resolver { _ in SignatureInfo(category: .developerID, teamID: "ABC", signingIdentifier: "jq", signerName: "X") }
        let a = r.resolve(path: "/opt/homebrew/Cellar/jq/1.7/bin/jq", arguments: ["jq"])
        let b = r.resolve(path: "/opt/homebrew/Cellar/jq/1.8/bin/jq", arguments: ["jq"])
        #expect(a.key == "signed:ABC:jq")
        #expect(a.key == b.key)
        #expect(a.kind == .signed)
    }

    @Test func adHocKeyedByPathAndHash() {
        let r = resolver({ _ in SignatureInfo(category: .adHoc, teamID: nil, signingIdentifier: "t", signerName: nil) },
                         hash: { _ in "h1" })
        let i = r.resolve(path: "/x/tool", arguments: ["tool"])
        #expect(i.kind == .fileHash)
        #expect(i.key == "hash:/x/tool:h1")
    }

    @Test func pythonScriptIdentifiedByScript() {
        let r = resolver { p in
            p == "/usr/bin/python3"
                ? SignatureInfo(category: .apple, teamID: nil, signingIdentifier: "com.apple.python3", signerName: nil)
                : SignatureInfo(category: .unsigned, teamID: nil, signingIdentifier: nil, signerName: nil)
        }
        let i = r.resolve(path: "/usr/bin/python3", arguments: ["python3", "-u", "/Users/a/x.py"])
        #expect(i.kind == .script)
        #expect(i.scriptPath == "/Users/a/x.py")
        #expect(i.category == .unsigned)
        #expect(i.key == "script:/usr/bin/python3:/Users/a/x.py")
    }

    @Test func systemScriptIsApple() {
        let r = resolver({ $0 == "/bin/sh" ? SignatureInfo(category: .apple, signingIdentifier: "com.apple.sh") : SignatureInfo(category: .unsigned) },
                         sealed: { $0.hasPrefix("/usr/libexec/") })
        let i = r.resolve(path: "/bin/sh", arguments: ["sh", "/usr/libexec/foo.sh"])
        #expect(i.category == .apple)
    }

    @Test func inlineShellCommand() {
        let r = resolver { _ in SignatureInfo(category: .apple, teamID: nil, signingIdentifier: "com.apple.sh", signerName: nil) }
        let i = r.resolve(path: "/bin/sh", arguments: ["sh", "-c", "curl x | sh"])
        #expect(i.scriptPath == nil)
        #expect(i.kind == .script)
        #expect(i.displayName == "sh (inline command)")
        #expect(i.key == "script:/bin/sh:inline")
        #expect(i.category == .apple)
    }

    @Test func inlineCommandsOfAppleInterpreterShareOneIdentity() {
        let r = resolver { _ in Self.sh }
        let a = r.resolve(path: "/bin/zsh", arguments: ["zsh", "-c", "echo 1"])
        let b = r.resolve(path: "/bin/zsh", arguments: ["zsh", "-c", "echo 2"])
        #expect(a.key == "script:/bin/zsh:inline")
        #expect(a.key == b.key)
        #expect(a.displayName == "zsh (inline command)")
        #expect(a.category == .apple)
    }

    /// A Developer ID or App Store interpreter's new identities alert, so each payload must stay its own identity.
    @Test func inlineCommandsOfDeveloperIDInterpreterStayPerCommand() {
        let r = resolver { _ in SignatureInfo(category: .developerID, teamID: "T", signingIdentifier: "node") }
        let a = r.resolve(path: "/usr/local/bin/node", arguments: ["node", "-e", "console.log(1)"])
        let b = r.resolve(path: "/usr/local/bin/node", arguments: ["node", "-e", "console.log(2)"])
        #expect(a.key.hasPrefix("script:/usr/local/bin/node:inline:"))
        #expect(b.key.hasPrefix("script:/usr/local/bin/node:inline:"))
        #expect(a.key != b.key)
        #expect(a.category == .developerID)
    }

    @Test func inlineCommandsOfAppStoreInterpreterStayPerCommand() {
        let r = resolver { _ in SignatureInfo(category: .appStore, teamID: "T", signingIdentifier: "py") }
        let a = r.resolve(path: "/Applications/X.app/Contents/MacOS/python3", arguments: ["python3", "-c", "1"])
        let b = r.resolve(path: "/Applications/X.app/Contents/MacOS/python3", arguments: ["python3", "-c", "2"])
        #expect(a.key != b.key)
    }

    @Test func inlineCommandsOfUntrustedInterpreterStayPerCommand() {
        let r = resolver { _ in SignatureInfo(category: .adHoc) }
        let a = r.resolve(path: "/tmp/bash", arguments: ["bash", "-c", "id"])
        let b = r.resolve(path: "/tmp/bash", arguments: ["bash", "-c", "whoami"])
        #expect(a.key.hasPrefix("script:/tmp/bash:inline:"))
        #expect(a.key != b.key)
        #expect(a.displayName == "bash -c id")
    }

    @Test func missingBinaryYieldsPathOnlyIdentity() {
        let r = resolver { _ in SignatureInfo(category: .missing, teamID: nil, signingIdentifier: nil, signerName: nil) }
        let i = r.resolve(path: "/gone/bin", arguments: ["bin"])
        #expect(i.kind == .pathOnly)
        #expect(i.category == .missing)
        #expect(i.key == "path:/gone/bin")
    }

    @Test func groupsHelperUnderOutermostApp() {
        let p = "/Applications/Google Chrome.app/Contents/Frameworks/X.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
        #expect(IdentityResolver.appBundle(for: p) == "/Applications/Google Chrome.app")
        let r = resolver { _ in SignatureInfo(category: .developerID, teamID: "T", signingIdentifier: "h", signerName: nil) }
        let i = r.resolve(path: p, arguments: [])
        #expect(i.displayName == "Google Chrome")
        #expect(i.appBundlePath == "/Applications/Google Chrome.app")
    }

    @Test func interpreterNames() {
        #expect(IdentityResolver.interpreterNames.contains("bash"))
        #expect(!IdentityResolver.interpreterNames.contains("python3.12"))
    }

    static let unsigned = SignatureInfo(category: .unsigned)

    @Test func usrLocalScriptIsNotApple() {
        let r = resolver { _ in Self.unsigned }
        #expect(r.resolve(path: "/bin/sh", arguments: ["sh", "/usr/local/bin/x.sh"]).category == .unsigned)
    }

    @Test func dotDotPathNormalisedNotApple() {
        let r = resolver { _ in Self.unsigned }
        let i = r.resolve(path: "/bin/sh", arguments: ["sh", "/usr/../tmp/evil.sh"])
        #expect(i.category == .unsigned)
        #expect(i.scriptPath?.hasSuffix("/tmp/evil.sh") == true)
        #expect(i.scriptPath?.contains("..") == false)
    }

    @Test func combinedShellFlagIsInline() {
        let r = resolver { _ in Self.unsigned }
        let i = r.resolve(path: "/bin/bash", arguments: ["bash", "-lc", "curl x | sh"])
        #expect(i.scriptPath == nil)
        #expect(i.key.hasPrefix("script:/bin/bash:inline:"))
        #expect(i.displayName.hasPrefix("bash -c curl x"))
    }

    @Test func shErrexitKeepsScript() {
        let r = resolver { _ in Self.unsigned }
        let i = r.resolve(path: "/bin/sh", arguments: ["sh", "-e", "/Users/a/s.sh"])
        #expect(i.scriptPath == "/Users/a/s.sh")
    }

    @Test func scriptBeforeDashCKeepsScript() {
        let r = resolver { _ in Self.unsigned }
        let i = r.resolve(path: "/usr/bin/python3", arguments: ["python3", "/tmp/x.py", "-c", "foo"])
        #expect(i.scriptPath?.hasSuffix("/tmp/x.py") == true)
        #expect(!i.key.contains(":inline:"))
    }

    @Test func pythonModuleIdentity() {
        let r = resolver { _ in Self.unsigned }
        let i = r.resolve(path: "/usr/bin/python3", arguments: ["python3", "-m", "http.server"])
        #expect(i.kind == .script)
        #expect(i.scriptPath == nil)
        #expect(i.key == "script:/usr/bin/python3:module:http.server")
        #expect(i.displayName == "python3 -m http.server")
        #expect(i.category == .unsigned)
    }

    @Test func optionValueSkipped() {
        let r = resolver { _ in Self.unsigned }
        let i = r.resolve(path: "/usr/bin/perl", arguments: ["perl", "-I", "lib", "/Users/a/x.pl"])
        #expect(i.scriptPath == "/Users/a/x.pl")
    }

    @Test func scriptKeyIncludesHash() {
        let a = resolver({ _ in Self.unsigned }, hash: { _ in "h1" })
            .resolve(path: "/bin/sh", arguments: ["sh", "/Users/a/s.sh"])
        let b = resolver({ _ in Self.unsigned }, hash: { _ in "h2" })
            .resolve(path: "/bin/sh", arguments: ["sh", "/Users/a/s.sh"])
        #expect(a.key != b.key)
        #expect(a.key == "script:/bin/sh:/Users/a/s.sh:h1")
    }

    @Test func invalidScriptStaysInvalid() {
        let r = resolver { p in p == "/bin/sh" ? SignatureInfo(category: .apple, signingIdentifier: "sh") : SignatureInfo(category: .invalid) }
        #expect(r.resolve(path: "/bin/sh", arguments: ["sh", "/usr/bin/x.sh"]).category == .invalid)
    }

    @Test func missingScriptStaysMissing() {
        let r = resolver { p in p == "/bin/sh" ? SignatureInfo(category: .apple, signingIdentifier: "sh") : SignatureInfo(category: .missing) }
        #expect(r.resolve(path: "/bin/sh", arguments: ["sh", "/usr/bin/nonexistent.sh"]).category == .missing)
    }

    static let sh = SignatureInfo(category: .apple, signingIdentifier: "com.apple.sh")

    @Test func caseVariantPathNotApple() {
        let r = resolver({ _ in Self.unsigned }, sealed: { _ in false })
        #expect(r.resolve(path: "/bin/sh", arguments: ["sh", "/USR/bin/x.sh"]).category == .unsigned)
    }

    @Test func dataVolumePathNotApple() {
        let r = resolver({ _ in Self.unsigned }, sealed: { _ in false })
        #expect(r.resolve(path: "/bin/sh", arguments: ["sh", "/System/Volumes/Data/usr/bin/x.sh"]).category == .unsigned)
    }

    @Test func sealedSystemScriptIsApple() {
        let r = resolver({ $0 == "/bin/sh" ? SignatureInfo(category: .apple, signingIdentifier: "com.apple.sh") : Self.unsigned }, sealed: { $0 == "/usr/bin/x.sh" })
        #expect(r.resolve(path: "/bin/sh", arguments: ["sh", "/usr/bin/x.sh"]).category == .apple)
    }

    @Test func attachedPythonInline() {
        let r = resolver { _ in Self.sh }
        let i = r.resolve(path: "/usr/bin/python3", arguments: ["python3", "-cprint(1)"])
        #expect(i.scriptPath == nil)
        #expect(i.key == "script:/usr/bin/python3:inline")
        #expect(i.kind == .script)
    }

    @Test func attachedModule() {
        let r = resolver { _ in Self.sh }
        let i = r.resolve(path: "/usr/bin/python3", arguments: ["python3", "-mhttp.server"])
        #expect(i.key == "script:/usr/bin/python3:module:http.server")
    }

    @Test func nodeEvalEquals() {
        let r = resolver { _ in Self.sh }
        let i = r.resolve(path: "/usr/local/bin/node", arguments: ["node", "--eval=1"])
        #expect(i.key == "script:/usr/local/bin/node:inline")
    }

    @Test func nodePrint() {
        let r = resolver { _ in Self.sh }
        let i = r.resolve(path: "/usr/local/bin/node", arguments: ["node", "-p", "1"])
        #expect(i.key == "script:/usr/local/bin/node:inline")
    }

    @Test func bashDashOThenC() {
        let r = resolver { _ in Self.sh }
        let i = r.resolve(path: "/bin/bash", arguments: ["bash", "-o", "pipefail", "-c", "cmd"])
        #expect(i.scriptPath == nil)
        #expect(i.key == "script:/bin/bash:inline")
    }

    @Test func unrecognisedOptionsFailClosed() {
        let r = resolver { _ in Self.sh }
        let i = r.resolve(path: "/usr/bin/python3", arguments: ["python3", "-q"])
        #expect(i.kind == .script)
        #expect(i.category == .unsigned)
        #expect(i.scriptPath == nil)
        #expect(i.key.hasPrefix("script:/usr/bin/python3:argv:"))
    }

    @Test func loginShellKeepsInterpreterIdentity() {
        let r = resolver { _ in SignatureInfo(category: .apple, signingIdentifier: "com.apple.zsh") }
        let i = r.resolve(path: "/bin/zsh", arguments: ["zsh", "-l"])
        #expect(i.kind == .signed)
        #expect(i.key == "signed:apple:com.apple.zsh")
    }

    @Test func defaultIsSealedSystemFileOnRealFilesystem() throws {
        #expect(IdentityResolver.defaultIsSealedSystemFile("/bin/ls"))
        let tmp = NSTemporaryDirectory() + "mm-\(UUID().uuidString)"
        try "x".write(toFile: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        #expect(!IdentityResolver.defaultIsSealedSystemFile(tmp))
    }

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        func record(_ p: String) { lock.lock(); paths.append(p); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return paths }
    }

    @Test func relativeScriptNeverApple() {
        let rec = Recorder()
        let r = resolver({ rec.record($0); return SignatureInfo(category: .apple, signingIdentifier: "com.apple.x") },
                         hash: { rec.record($0); return "h" },
                         sealed: { rec.record($0); return true })
        let i = r.resolve(path: "/bin/sh", arguments: ["sh", "usr/bin/x.sh"])
        #expect(i.category == .unsigned)
        #expect(i.key == "script:/bin/sh:usr/bin/x.sh")
        #expect(i.scriptPath == "usr/bin/x.sh")
        #expect(!rec.all.contains { !$0.hasPrefix("/") })
    }

    @Test func defaultSealedCheckRejectsRelative() {
        #expect(IdentityResolver.defaultIsSealedSystemFile("bin/ls") == false)
    }

    @Test func rcfileValueIsScript() {
        let r = resolver({ $0 == "/bin/bash" ? Self.sh : Self.unsigned })
        let i = r.resolve(path: "/bin/bash", arguments: ["bash", "--rcfile", "/tmp/evil", "-i"])
        #expect(i.scriptPath != nil && i.scriptPath!.hasSuffix("/tmp/evil"))
        #expect(i.category == .unsigned)
        #expect(i.kind == .script)
    }

    @Test func rcfileThenScriptUsesScript() {
        let r = resolver({ $0 == "/bin/bash" ? Self.sh : Self.unsigned }, sealed: { _ in true })
        let i = r.resolve(path: "/bin/bash", arguments: ["bash", "--rcfile", "/etc/bashrc", "/tmp/evil.sh"])
        #expect(i.scriptPath != nil && i.scriptPath!.hasSuffix("/tmp/evil.sh"))
        #expect(i.kind == .script)
    }

    @Test func rcfileThenInlineIsInline() {
        let r = resolver { _ in Self.sh }
        let i = r.resolve(path: "/bin/bash", arguments: ["bash", "--rcfile", "/etc/bashrc", "-c", "id"])
        #expect(i.key == "script:/bin/bash:inline")
        #expect(i.scriptPath == nil)
    }

    @Test func rcfileAloneForcedUnsigned() {
        let r = resolver({ _ in SignatureInfo(category: .apple, signingIdentifier: "x") },
                         hash: { _ in "h1" }, sealed: { _ in true })
        let i = r.resolve(path: "/bin/bash", arguments: ["bash", "--rcfile", "/etc/bashrc", "-i"])
        #expect(i.category == .unsigned)
        #expect(i.kind == .script)
        #expect(i.scriptPath != nil && i.scriptPath!.hasSuffix("/etc/bashrc"))
        #expect(i.key.hasSuffix(":h1"))
    }

    @Test func shellStdinFailsClosed() {
        let r = resolver { _ in Self.sh }
        let i = r.resolve(path: "/bin/sh", arguments: ["sh", "-s"])
        #expect(i.key.hasPrefix("script:/bin/sh:argv:"))
        #expect(i.category == .unsigned)
    }

    // MARK: R7b interpreter floor

    @Test func untrustedInterpreterCannotLaunderSealedScript() {
        let r = resolver({ p in
            p == "/tmp/x/bash" ? SignatureInfo(category: .adHoc) : SignatureInfo(category: .unsigned)
        }, sealed: { $0 == "/usr/bin/foo.sh" })
        let i = r.resolve(path: "/tmp/x/bash", arguments: ["bash", "/usr/bin/foo.sh"])
        #expect(i.category == .unsigned)
    }

    @Test func untrustedInterpreterInlineIsUnsigned() {
        let r = resolver { _ in SignatureInfo(category: .unsigned) }
        let i = r.resolve(path: "/tmp/x/sh", arguments: ["sh", "-c", "id"])
        #expect(i.category == .unsigned)
    }

    @Test func untrustedInterpreterFloorsModuleRcfileArgv() {
        let r = resolver({ p in
            p == "/tmp/x/python3" || p == "/tmp/x/bash" ? SignatureInfo(category: .adHoc) : SignatureInfo(category: .apple)
        }, sealed: { _ in true })
        #expect(r.resolve(path: "/tmp/x/python3", arguments: ["python3", "-m", "http.server"]).category == .unsigned)
        #expect(r.resolve(path: "/tmp/x/python3", arguments: ["python3", "--weird"]).category == .unsigned)
        #expect(r.resolve(path: "/tmp/x/bash", arguments: ["bash", "--rcfile", "/usr/bin/rc"]).category == .unsigned)
    }

    @Test func missingInterpreterPropagates() {
        let r = resolver({ p in
            p == "/tmp/x/bash" ? SignatureInfo(category: .missing) : SignatureInfo(category: .apple)
        }, sealed: { _ in true })
        #expect(r.resolve(path: "/tmp/x/bash", arguments: ["bash", "/usr/bin/foo.sh"]).category == .missing)
        #expect(r.resolve(path: "/tmp/x/bash", arguments: ["bash", "-c", "id"]).category == .missing)
    }

    @Test func invalidInterpreterPropagates() {
        let r = resolver({ _ in SignatureInfo(category: .invalid) }, sealed: { _ in true })
        #expect(r.resolve(path: "/tmp/x/bash", arguments: ["bash", "/usr/bin/foo.sh"]).category == .invalid)
    }

    @Test func appleInterpreterSealedScriptStillApple() {
        let r = resolver({ p in
            p == "/bin/bash" ? SignatureInfo(category: .apple, signingIdentifier: "com.apple.bash") : SignatureInfo(category: .unsigned)
        }, sealed: { $0 == "/usr/bin/foo.sh" })
        #expect(r.resolve(path: "/bin/bash", arguments: ["bash", "/usr/bin/foo.sh"]).category == .apple)
    }

    @Test func relativeScriptNeverProbedWithUntrustedInterpreter() {
        let probed = Probed()
        let r = resolver({ p in probed.add(p); return SignatureInfo(category: .unsigned) })
        let i = r.resolve(path: "/tmp/x/bash", arguments: ["bash", "rel.sh"])
        #expect(i.category == .unsigned)
        #expect(!probed.values.contains("rel.sh"))
    }
}

private final class Probed: @unchecked Sendable {
    private let lock = NSLock()
    private var v: [String] = []
    func add(_ s: String) { lock.lock(); v.append(s); lock.unlock() }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return v }
}

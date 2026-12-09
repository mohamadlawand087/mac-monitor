import Testing
@testable import MacMonitorCore

@Suite struct IdentityResolverTests {
    func resolver(_ sig: @escaping @Sendable (String) -> SignatureInfo,
                  hash: @escaping @Sendable (String) -> String? = { _ in nil }) -> IdentityResolver {
        IdentityResolver(signature: sig, fileHash: hash)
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
        let r = resolver { _ in SignatureInfo(category: .unsigned, teamID: nil, signingIdentifier: nil, signerName: nil) }
        let i = r.resolve(path: "/bin/sh", arguments: ["sh", "/usr/libexec/foo.sh"])
        #expect(i.category == .apple)
    }

    @Test func inlineShellCommand() {
        let r = resolver { _ in SignatureInfo(category: .apple, teamID: nil, signingIdentifier: "com.apple.sh", signerName: nil) }
        let i = r.resolve(path: "/bin/sh", arguments: ["sh", "-c", "curl x | sh"])
        #expect(i.scriptPath == nil)
        #expect(i.kind == .script)
        #expect(i.displayName.hasPrefix("sh -c curl x"))
        #expect(i.key.hasPrefix("script:/bin/sh:inline:"))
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
}

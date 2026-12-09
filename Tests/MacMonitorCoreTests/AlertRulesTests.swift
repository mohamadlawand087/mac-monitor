import Testing
import Foundation
@testable import MacMonitorCore

private let rules = AlertRules(devFolders: DevFolderMatcher(projectRoots: ["/Users/u/code"], home: "/Users/u"))

private func rec(_ cat: SignatureCategory, kind: IdentityKind = .signed, path: String = "/Applications/Foo.app/Contents/MacOS/Foo",
                 script: String? = nil, known: Bool = false, isNew: Bool = true) -> IdentityRecord {
    IdentityRecord(id: 1,
                   identity: Identity(key: "k", kind: kind, displayName: "Foo", path: path, scriptPath: script, category: cat),
                   firstSeen: Date(), known: known, baseline: false, isNew: isNew)
}

private let devPath = "/Users/u/code/proj/.build/debug/tool"

private func item(program: String? = "/usr/local/bin/x") -> StartupItem {
    StartupItem(plistPath: "/Library/LaunchDaemons/x.plist", label: program == nil ? nil : "x", program: program,
                arguments: [], runAtLoad: true, keepAlive: false, contentHash: "h")
}

@Test func noAlertsBeforeBaseline() {
    #expect(rules.evaluate(process: rec(.unsigned), baselineComplete: false) == nil)
    #expect(rules.evaluate(startup: item(), change: .new(id: 1), known: false, baselineComplete: false) == nil)
}

@Test func unsignedNotDevBuildAlerts() {
    let d = rules.evaluate(process: rec(.adHoc, path: "/tmp/foo"), baselineComplete: true)
    #expect(d?.reason == .unsignedProcess)
    #expect(d?.title == "Unsigned program running")
    #expect(d?.detail == "Foo\n/tmp/foo")
}

@Test func devBuildSuppressed() {
    #expect(rules.evaluate(process: rec(.adHoc, path: devPath), baselineComplete: true) == nil)
    #expect(rules.evaluate(process: rec(.unsigned, path: devPath), baselineComplete: true) == nil)
}

@Test func invalidInDevFolderStillAlerts() {
    #expect(rules.evaluate(process: rec(.invalid, path: devPath), baselineComplete: true)?.reason == .unsignedProcess)
}

@Test func missingBinaryAlerts() {
    #expect(rules.evaluate(process: rec(.missing, path: "/gone/bin"), baselineComplete: true)?.reason == .unsignedProcess)
    #expect(rules.evaluate(process: rec(.missing, path: devPath), baselineComplete: true)?.reason == .unsignedProcess)
}

@Test func knownSuppressed() {
    #expect(rules.evaluate(process: rec(.unsigned, path: "/tmp/foo", known: true), baselineComplete: true) == nil)
}

@Test func newDeveloperIDAlertsOnce() {
    let d = rules.evaluate(process: rec(.developerID, isNew: true), baselineComplete: true)
    #expect(d?.reason == .newIdentity)
    #expect(d?.title == "New program seen")
    #expect(rules.evaluate(process: rec(.developerID, isNew: false), baselineComplete: true) == nil)
}

@Test func newAppleIdentityNoAlert() {
    #expect(rules.evaluate(process: rec(.apple, isNew: true), baselineComplete: true) == nil)
}

@Test func appleScriptNeverAlerts() {
    let r = rec(.apple, kind: .script, path: "/usr/bin/python3", script: "/usr/bin/foo.py", isNew: true)
    #expect(rules.evaluate(process: r, baselineComplete: true) == nil)
}

@Test func unsignedScriptViaApplePythonAlerts() {
    let r = rec(.unsigned, kind: .script, path: "/usr/bin/python3", script: "/Users/u/Downloads/x.py")
    let d = rules.evaluate(process: r, baselineComplete: true)
    #expect(d?.reason == .unsignedProcess)
    #expect(d?.detail == "Foo\n/Users/u/Downloads/x.py")
}

@Test func unsignedScriptInDevFolderSuppressed() {
    let r = rec(.unsigned, kind: .script, path: "/usr/bin/python3", script: "/Users/u/code/proj/target/x.py")
    #expect(rules.evaluate(process: r, baselineComplete: true) == nil)
}

@Test func newStartupItemAlerts() {
    let d = rules.evaluate(startup: item(), change: .new(id: 1), known: false, baselineComplete: true)
    #expect(d?.reason == .newStartupItem)
    #expect(d?.title == "New startup item")
    #expect(d?.detail == "/Library/LaunchDaemons/x.plist\n/usr/local/bin/x")
}

@Test func changedKnownStartupItemAlerts() {
    let d = rules.evaluate(startup: item(), change: .changed(id: 1), known: true, baselineComplete: true)
    #expect(d?.reason == .changedStartupItem)
    #expect(d?.title == "Startup item changed")
}

@Test func unchangedNoAlert() {
    #expect(rules.evaluate(startup: item(), change: .unchanged(id: 1), known: false, baselineComplete: true) == nil)
}

@Test func placeholderStartupItemAlertsAsNew() {
    let d = rules.evaluate(startup: item(program: nil), change: .new(id: 1), known: false, baselineComplete: true)
    #expect(d?.reason == .newStartupItem)
    #expect(d?.detail.contains("(unreadable)") == true)
}

@Test func detailSanitizesNewlines() {
    let r = IdentityRecord(id: 1,
        identity: Identity(key: "k", kind: .signed, displayName: "evil\nApple Safe", path: "/tmp/foo", category: .adHoc),
        firstSeen: Date(), known: false, baseline: false, isNew: true)
    #expect(rules.evaluate(process: r, baselineComplete: true)?.detail == "evil?Apple Safe\n/tmp/foo")
}

@Test func detailSanitizesBidi() {
    let d = rules.evaluate(process: rec(.adHoc, path: "/tmp/a\u{202E}fdp.exe"), baselineComplete: true)
    #expect(d?.detail == "Foo\n/tmp/a?fdp.exe")
}

@Test func sanitizeStartupFieldsAndHelper() {
    let it = StartupItem(plistPath: "/L/x\r.plist", label: "x", program: "/bin/a\u{2028}b\u{2067}c\u{200F}",
                         arguments: [], runAtLoad: true, keepAlive: false, contentHash: "h")
    #expect(rules.evaluate(startup: it, change: .new(id: 1), known: false, baselineComplete: true)?.detail
            == "/L/x?.plist\n/bin/a?b?c?")
    #expect(AlertRules.sanitize("a\tb café 日本") == "a?b café 日本")
}

import Testing
import Foundation
import SQLite3
@testable import MacMonitorCore

// MARK: Helpers

private final class ChainProcessSource: ProcessSource, @unchecked Sendable {
    let parents: [Int32: Int32]
    let paths: [Int32: String]
    init(parents: [Int32: Int32], paths: [Int32: String]) {
        self.parents = parents
        self.paths = paths
    }
    func allPIDs() -> [Int32] { Array(paths.keys) }
    func executablePath(pid: Int32) -> String? { paths[pid] }
    func arguments(pid: Int32) -> [String]? { nil }
    func energy(pid: Int32) -> EnergyReading? { nil }
    func startTime(pid: Int32) -> UInt64? { nil }
    func parentPID(pid: Int32) -> Int32? { parents[pid] }
    func topPower() -> [Int32: Double] { [:] }
}

private func tempDir() throws -> String {
    let d = NSTemporaryDirectory() + "prov-" + UUID().uuidString
    try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
    return d
}

private func cleanup(_ dir: String) {
    try? FileManager.default.removeItem(atPath: dir)
}

private func touch(_ path: String, _ contents: String = "x") throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                            withIntermediateDirectories: true)
    try Data(contents.utf8).write(to: URL(fileURLWithPath: path))
}

private func inspector(_ procs: ProcessSource = ChainProcessSource(parents: [:], paths: [:]),
                       brew: [String] = [], db: String = "/nonexistent/quarantine.db") -> ProvenanceInspector {
    ProvenanceInspector(processes: procs, quarantineDB: db, brewPrefixes: brew,
                        isSealedSystemFile: { _ in false }, runPkgutil: { _ in nil })
}

private func empty(_ now: Date = Date(timeIntervalSince1970: 0)) -> CapturedProvenance {
    CapturedProvenance(capturedAt: now, parentChain: [], quarantine: nil, whereFroms: [],
                       hasProvenanceXattr: false, homebrew: nil, fileCreated: nil, fileModified: nil,
                       onSealedSystemVolume: false, appStore: false)
}

private let chromeDate = Date(timeIntervalSince1970: TimeInterval(0x6553f100))

// MARK: Quarantine

@Test func parsesQuarantineXattr() throws {
    let q = try #require(QuarantineReader.parseXattr("0083;6553f100;Google Chrome;A1B2C3D4-0000-0000-0000-000000000001"))
    #expect(q.agent == "Google Chrome")
    #expect(q.date == chromeDate)
    #expect(q.eventID == "A1B2C3D4-0000-0000-0000-000000000001")
    #expect(q.dataURL == nil && q.originURL == nil)
}

@Test func parseXattrRejectsGarbage() {
    #expect(QuarantineReader.parseXattr("") == nil)
    #expect(QuarantineReader.parseXattr("nothex") == nil)
    let q = QuarantineReader.parseXattr("0081;zz;;")
    #expect(q?.agent == nil && q?.date == nil && q?.eventID == nil)
}

@Test func quarantineURLsFromDB() throws {
    let pathRoot = try tempDir()
    defer { cleanup(pathRoot) }
    let path = pathRoot + "/q.db"
    let db = try SQLiteDB(path: path)
    try db.exec("""
        CREATE TABLE LSQuarantineEvent (LSQuarantineEventIdentifier TEXT PRIMARY KEY NOT NULL,
          LSQuarantineTimeStamp REAL, LSQuarantineAgentName TEXT,
          LSQuarantineDataURLString TEXT, LSQuarantineOriginURLString TEXT);
        INSERT INTO LSQuarantineEvent VALUES ('EV-1', 0, 'Safari', 'https://dl.example.com/a.zip', 'https://www.example.com/page');
        """)
    let r = QuarantineReader.lookupURLs(eventID: "EV-1", dbPath: path)
    #expect(r.data == "https://dl.example.com/a.zip")
    #expect(r.origin == "https://www.example.com/page")
    let missing = QuarantineReader.lookupURLs(eventID: "nope", dbPath: path)
    #expect(missing.data == nil && missing.origin == nil)
    let noDB = QuarantineReader.lookupURLs(eventID: "EV-1", dbPath: path + ".absent")
    #expect(noDB.data == nil && noDB.origin == nil)
    #expect(!FileManager.default.fileExists(atPath: path + ".absent"))
}

@Test func readsRealXattrFromTempFile() throws {
    let dir = try tempDir()
    defer { cleanup(dir) }
    let file = dir + "/tool"
    try touch(file)
    let q = "0083;6553f100;Google Chrome;EV-2"
    #expect(setxattr(file, "com.apple.quarantine", q, q.utf8.count, 0, 0) == 0)
    let froms = try PropertyListSerialization.data(fromPropertyList: ["https://a.example/x", "https://a.example/"],
                                                   format: .binary, options: 0)
    let rc = froms.withUnsafeBytes { setxattr(file, "com.apple.metadata:kMDItemWhereFroms", $0.baseAddress, froms.count, 0, 0) }
    #expect(rc == 0)

    let dbPath = dir + "/q.db"
    let db = try SQLiteDB(path: dbPath)
    try db.exec("""
        CREATE TABLE LSQuarantineEvent (LSQuarantineEventIdentifier TEXT, LSQuarantineDataURLString TEXT,
          LSQuarantineOriginURLString TEXT);
        INSERT INTO LSQuarantineEvent VALUES ('EV-2', 'https://dl.example.com/tool', NULL);
        """)

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let p = inspector(db: dbPath).capture(path: file, pid: nil, now: now)
    #expect(p.capturedAt == now)
    #expect(p.quarantine?.agent == "Google Chrome")
    #expect(p.quarantine?.eventID == "EV-2")
    #expect(p.quarantine?.dataURL == "https://dl.example.com/tool")
    #expect(p.quarantine?.originURL == nil)
    #expect(p.whereFroms == ["https://a.example/x", "https://a.example/"])
    #expect(p.fileCreated != nil && p.fileModified != nil)
    #expect(p.homebrew == nil && !p.appStore && !p.onSealedSystemVolume)
}

@Test func quarantineReadFromContainingBundle() throws {
    let dir = try tempDir()
    defer { cleanup(dir) }
    let app = dir + "/Foo.app"
    let exe = app + "/Contents/MacOS/Foo"
    try touch(exe)
    let q = "0083;6553f100;Safari;EV-3"
    #expect(setxattr(app, "com.apple.quarantine", q, q.utf8.count, 0, 0) == 0)
    try touch(app + "/Contents/_MASReceipt/receipt")
    let p = inspector().capture(path: exe, pid: nil, now: Date())
    #expect(p.quarantine?.agent == "Safari")
    #expect(p.appStore)
}

@Test func missingFileCapturesNothing() {
    let p = inspector().capture(path: "/nonexistent/\(UUID().uuidString)", pid: nil, now: Date())
    #expect(p.quarantine == nil && p.whereFroms.isEmpty && p.homebrew == nil)
    #expect(p.fileCreated == nil && p.fileModified == nil && !p.hasProvenanceXattr)
    #expect(p.parentChain.isEmpty)
}

// MARK: Homebrew

@Test func homebrewFormulaFromCellarPath() throws {
    let prefix = try tempDir()
    defer { cleanup(prefix) }
    let bin = prefix + "/Cellar/jq/1.8/bin/jq"
    try touch(bin)
    try touch(prefix + "/Cellar/jq/1.8/INSTALL_RECEIPT.json", #"{"homebrew_version": "4", "time": 1700000000}"#)
    try FileManager.default.createDirectory(atPath: prefix + "/bin", withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: prefix + "/bin/jq", withDestinationPath: "../Cellar/jq/1.8/bin/jq")

    let expected = HomebrewInfo(name: "jq", version: "1.8", kind: "formula",
                                installedAt: Date(timeIntervalSince1970: 1_700_000_000))
    let ins = inspector(brew: [prefix])
    #expect(ins.capture(path: bin, pid: nil, now: Date()).homebrew == expected)
    #expect(ins.capture(path: prefix + "/bin/jq", pid: nil, now: Date()).homebrew == expected)
}

@Test func homebrewFormulaWithoutReceiptUsesDirDate() throws {
    let prefix = try tempDir()
    defer { cleanup(prefix) }
    try touch(prefix + "/Cellar/rg/14/bin/rg")
    let h = try #require(inspector(brew: [prefix]).capture(path: prefix + "/Cellar/rg/14/bin/rg", pid: nil, now: Date()).homebrew)
    #expect(h.name == "rg" && h.version == "14" && h.kind == "formula")
    #expect(h.installedAt != nil)
}

@Test func homebrewCaskAppMatchedByCaskroomName() throws {
    let prefix = try tempDir()
    defer { cleanup(prefix) }
    let apps = try tempDir()
    defer { cleanup(apps) }
    let exe = apps + "/Foo.app/Contents/MacOS/Foo"
    try touch(exe)
    try FileManager.default.createDirectory(atPath: prefix + "/Caskroom/foo/2.0", withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: prefix + "/Caskroom/foo/2.0/Foo.app", withDestinationPath: apps + "/Foo.app")
    try touch(prefix + "/Caskroom/foo/.metadata/INSTALL_RECEIPT.json", #"{"time": 1700000500}"#)

    let p = inspector(brew: [prefix]).capture(path: exe, pid: nil, now: Date())
    #expect(p.homebrew == HomebrewInfo(name: "foo", version: "2.0", kind: "cask",
                                       installedAt: Date(timeIntervalSince1970: 1_700_000_500)))
}

@Test func caskScanIsCachedForAnHour() throws {
    let prefix = try tempDir()
    defer { cleanup(prefix) }
    let appsRoot = try tempDir()
    defer { cleanup(appsRoot) }
    let apps = appsRoot + "/Applications"
    let exe = apps + "/Bar.app/Contents/MacOS/Bar"
    try touch(exe)
    let ins = inspector(brew: [prefix])
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(ins.capture(path: exe, pid: nil, now: t0).homebrew == nil)

    try FileManager.default.createDirectory(atPath: prefix + "/Caskroom/bar/1.0/Bar.app", withIntermediateDirectories: true)
    #expect(ins.capture(path: exe, pid: nil, now: t0.addingTimeInterval(1800)).homebrew == nil)  // cached scan
    #expect(ins.capture(path: exe, pid: nil, now: t0.addingTimeInterval(3600)).homebrew?.name == "bar")
}

@Test func caskNameMatchOnlyInsideApplicationsFolder() throws {
    let prefix = try tempDir()
    defer { cleanup(prefix) }
    try FileManager.default.createDirectory(atPath: prefix + "/Caskroom/discord/1.0/Discord.app", withIntermediateDirectories: true)
    let lookalikeRoot = try tempDir()
    defer { cleanup(lookalikeRoot) }
    let lookalike = lookalikeRoot + "/Discord.app/Contents/MacOS/Discord"
    try touch(lookalike)
    #expect(inspector(brew: [prefix]).capture(path: lookalike, pid: nil, now: Date()).homebrew == nil)
}

// MARK: Parent chain

@Test func parentChainStopsAtLaunchd() {
    let procs = ChainProcessSource(parents: [500: 400, 400: 1],
                                   paths: [500: "/bin/child", 400: "/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal",
                                           1: "/sbin/launchd"])
    let p = inspector(procs).capture(path: "/bin/child", pid: 500, now: Date())
    #expect(p.parentChain == [
        ParentLink(pid: 400, path: "/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal", name: "Terminal"),
        ParentLink(pid: 1, path: "/sbin/launchd", name: "launchd"),
    ])
}

@Test func parentChainCappedAtFourAndSurvivesGaps() {
    let procs = ChainProcessSource(parents: [10: 9, 9: 8, 8: 7, 7: 6, 6: 5, 5: 1],
                                   paths: [9: "/bin/a", 8: "/bin/b", 7: "/bin/c", 6: "/bin/d"])
    let chain = inspector(procs).capture(path: "/x", pid: 10, now: Date()).parentChain
    #expect(chain.map(\.pid) == [9, 8, 7, 6])
    #expect(chain.map(\.name) == ["a", "b", "c", "d"])

    let gap = ChainProcessSource(parents: [10: 9], paths: [:])  // 9's path unreadable, 9's parent unknown
    #expect(inspector(gap).capture(path: "/x", pid: 10, now: Date()).parentChain == [ParentLink(pid: 9, path: nil, name: "pid 9")])

    let loop = ChainProcessSource(parents: [10: 10], paths: [10: "/bin/x"])
    #expect(inspector(loop).capture(path: "/x", pid: 10, now: Date()).parentChain.isEmpty)
}

// MARK: Origin line

@Test func originLineDownloaded() {
    var p = empty()
    p.quarantine = QuarantineInfo(agent: "Google Chrome", date: chromeDate, eventID: "E",
                                  dataURL: "https://dl.example.com/a.zip", originURL: "https://www.example.com/page")
    #expect(OriginSummary.line(p, now: chromeDate.addingTimeInterval(7200)) == "Downloaded by Google Chrome from example.com · 2h ago")
    #expect(OriginSummary.line(p, now: chromeDate.addingTimeInterval(30)) == "Downloaded by Google Chrome from example.com · just now")
    #expect(OriginSummary.line(p, now: chromeDate.addingTimeInterval(179)) == "Downloaded by Google Chrome from example.com · 2m ago")
    #expect(OriginSummary.line(p, now: chromeDate.addingTimeInterval(3 * 86400 + 5)) == "Downloaded by Google Chrome from example.com · 3d ago")

    p.quarantine = QuarantineInfo(agent: nil, date: nil, eventID: nil, dataURL: "https://dl.example.com/a.zip", originURL: nil)
    #expect(OriginSummary.line(p, now: chromeDate) == "Downloaded from dl.example.com")
    p.quarantine = QuarantineInfo(agent: "curl", date: nil, eventID: nil, dataURL: nil, originURL: nil)
    #expect(OriginSummary.line(p, now: chromeDate) == "Downloaded by curl")
}

@Test func originLineHomebrew() {
    var p = empty()
    p.homebrew = HomebrewInfo(name: "jq", version: "1.8", kind: "formula", installedAt: nil)
    p.parentChain = [ParentLink(pid: 2, path: nil, name: "zsh")]
    #expect(OriginSummary.line(p, now: Date()) == "Installed by Homebrew (jq 1.8)")
}

@Test func originLineHomebrewBeatsAnonymousQuarantine() {
    // Homebrew casks carry a quarantine xattr with no agent and no URLs: the cask says more.
    var p = empty()
    p.quarantine = QuarantineInfo(agent: nil, date: chromeDate, eventID: "E", dataURL: nil, originURL: nil)
    p.homebrew = HomebrewInfo(name: "ghostty", version: "1.4.0", kind: "cask", installedAt: nil)
    #expect(OriginSummary.line(p, now: chromeDate) == "Installed by Homebrew (ghostty 1.4.0)")
    p.homebrew = nil
    #expect(OriginSummary.line(p, now: chromeDate.addingTimeInterval(7200)) == "Downloaded · 2h ago")
}

@Test func originLineAppStoreAndSealed() {
    var p = empty()
    p.onSealedSystemVolume = true
    #expect(OriginSummary.line(p, now: Date()) == "Part of macOS")
    p.appStore = true
    #expect(OriginSummary.line(p, now: Date()) == "From the Mac App Store")
}

@Test func originLineParentChain() {
    var p = empty()
    p.parentChain = [ParentLink(pid: 3, path: "/bin/zsh", name: "zsh"),
                     ParentLink(pid: 2, path: nil, name: "Terminal")]
    #expect(OriginSummary.line(p, now: Date()) == "Started by Terminal → zsh")
    p.parentChain = ["a", "b", "c", "d"].enumerated().map { ParentLink(pid: Int32($0.offset + 2), path: nil, name: $0.element) }
    #expect(OriginSummary.line(p, now: Date()) == "Started by c → b → a")
}

@Test func originLineNilWhenNothingKnown() {
    #expect(OriginSummary.line(empty(), now: Date()) == nil)
}

@Test func originLineSanitized() throws {
    var p = empty()
    p.quarantine = QuarantineInfo(agent: "Evil\nApple", date: nil, eventID: nil, dataURL: nil, originURL: nil)
    let line = try #require(OriginSummary.line(p, now: Date()))
    #expect(line.contains("Evil?Apple"))
    #expect(!line.contains("\n"))
}

// MARK: On demand

@Test func parsesPkgutilOutput() {
    let out = """
        volume: /
        path: /Applications/Foo.app/Contents/MacOS/Foo

        pkgid: com.example.foo
        pkg-version: 1.2.3
        install-time: 1700000000
        uid: 0

        pkgid: com.example.other
        pkg-version: 9
        install-time: 1
        """
    #expect(ProvenanceInspector.parsePkgutil(out) == PackageReceipt(id: "com.example.foo", version: "1.2.3",
                                                                     installDate: Date(timeIntervalSince1970: 1_700_000_000)))
    #expect(ProvenanceInspector.parsePkgutil("volume: /\npath: /bin/ls\n") == nil)
    #expect(ProvenanceInspector.parsePkgutil("pkgid: x\n") == PackageReceipt(id: "x", version: nil, installDate: nil))
}

@Test func onDemandUsesInjectedPkgutilAndBundleInfo() throws {
    let dir = try tempDir()
    defer { cleanup(dir) }
    let app = dir + "/Foo.app"
    let exe = app + "/Contents/MacOS/Foo"
    try touch(exe)
    let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.example.foo",
                                                                     "CFBundleShortVersionString": "3.1"],
                                                  format: .xml, options: 0)
    try info.write(to: URL(fileURLWithPath: app + "/Contents/Info.plist"))
    let seen = LockedBox<[String]>([])
    let ins = ProvenanceInspector(processes: ChainProcessSource(parents: [:], paths: [:]), quarantineDB: "/nonexistent",
                                  brewPrefixes: [], isSealedSystemFile: { _ in false },
                                  runPkgutil: { path in seen.mutate { $0.append(path) }; return "pkgid: com.example.foo\n" })
    let d = ins.onDemand(path: exe)
    #expect(seen.mutate { $0 } == [exe])
    #expect(d.packageReceipt?.id == "com.example.foo")
    #expect(d.bundleID == "com.example.foo")
    #expect(d.bundleVersion == "3.1")
    #expect(d.notarized == nil)  // unsigned temp file: not confirmed locally
}

@Test func realOnDemandForSystemBinary() {
    let d = ProvenanceInspector(processes: LibprocProcessSource()).onDemand(path: "/bin/ls")
    _ = d.notarized       // nil or a value: both acceptable
    _ = d.packageReceipt  // usually nil on a sealed system volume
    #expect(d.notarized == nil)  // Apple platform binaries are never notarized: nil, not false
    #expect(d.bundleID == nil)
}

@Test func notarizedNeverFalse() throws {
    let dir = try tempDir()
    defer { cleanup(dir) }
    let copy = dir + "/ls"
    try FileManager.default.copyItem(atPath: "/bin/ls", toPath: copy)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    p.arguments = ["--force", "--sign", "-", copy]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try p.run()
    p.waitUntilExit()
    #expect(p.terminationStatus == 0)
    #expect(ProvenanceInspector.notarized(copy) == nil)
    #expect(ProvenanceInspector(processes: LibprocProcessSource()).onDemand(path: copy).notarized == nil)
}

@Test func capturedProvenanceRoundTripsJSON() throws {
    var p = empty(Date(timeIntervalSince1970: 1_800_000_000))
    p.quarantine = QuarantineInfo(agent: "a", date: chromeDate, eventID: "e", dataURL: nil, originURL: "o")
    p.parentChain = [ParentLink(pid: 1, path: "/sbin/launchd", name: "launchd")]
    p.homebrew = HomebrewInfo(name: "jq", version: "1.8", kind: "formula", installedAt: chromeDate)
    let enc = JSONEncoder()
    enc.dateEncodingStrategy = .secondsSince1970
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .secondsSince1970
    #expect(try dec.decode(CapturedProvenance.self, from: enc.encode(p)) == p)
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    func mutate<R>(_ f: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return f(&value) }
}

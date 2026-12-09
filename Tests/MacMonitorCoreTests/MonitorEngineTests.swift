import Testing
import Foundation
@testable import MacMonitorCore

// MARK: Fakes

private final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    func mutate<R>(_ f: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return f(&value) }
}

private final class FakeProcessSource: ProcessSource, @unchecked Sendable {
    let paths = Locked<[Int32: String?]>([:])  // pid present; value nil = path lookup fails
    let args = Locked<[Int32: [String]]>([:])
    let readings = Locked<[Int32: EnergyReading?]>([:])
    let topPowerTable = Locked<[Int32: Double]>([:])
    let topCalls = Locked(0)
    let starts = Locked<[Int32: UInt64]>([:])

    func add(_ pid: Int32, _ path: String?) { paths.mutate { $0[pid] = .some(path) } }
    func remove(_ pid: Int32) { _ = paths.mutate { $0.removeValue(forKey: pid) } }

    func allPIDs() -> [Int32] { Array(paths.get().keys) }
    func executablePath(pid: Int32) -> String? { paths.get()[pid] ?? nil }
    func arguments(pid: Int32) -> [String]? {
        args.get()[pid] ?? (executablePath(pid: pid).map { [$0] })
    }
    func energy(pid: Int32) -> EnergyReading? { readings.get()[pid] ?? nil }
    func startTime(pid: Int32) -> UInt64? { paths.get()[pid] == nil ? nil : (starts.get()[pid] ?? 1) }
    func parentPID(pid: Int32) -> Int32? { paths.get()[pid] == nil ? nil : 1 }
    func topPower() -> [Int32: Double] { topCalls.mutate { $0 += 1 }; return topPowerTable.get() }
}

/// Records every capture; returns `result` with the given capture time.
private final class FakeProvenance: ProvenanceSource, @unchecked Sendable {
    let calls = Locked<[(path: String, pid: Int32?)]>([])
    let result = Locked(CapturedProvenance(capturedAt: Date(timeIntervalSince1970: 0), parentChain: [], quarantine: nil,
                                           whereFroms: [], hasProvenanceXattr: false, homebrew: nil, fileCreated: nil,
                                           fileModified: nil, onSealedSystemVolume: false, appStore: false))
    let onDemandCalls = Locked(0)

    func capture(path: String, pid: Int32?, now: Date) -> CapturedProvenance {
        calls.mutate { $0.append((path, pid)) }
        var r = result.get()
        r.capturedAt = now
        return r
    }
    func onDemand(path: String) -> OnDemandProvenance {
        onDemandCalls.mutate { $0 += 1 }
        return OnDemandProvenance(packageReceipt: nil, notarized: nil, bundleID: nil, bundleVersion: nil)
    }
}

private actor RecordingSink: AlertSink {
    var delivered: [FlagRecord] = []
    var summaries: [(title: String, body: String)] = []
    func deliver(_ flag: FlagRecord) async { delivered.append(flag) }
    func deliverSummary(title: String, body: String) async { summaries.append((title, body)) }
}

/// Signature categories by path; anything unlisted is a Developer ID program.
private func fakeResolver(_ categories: Locked<[String: SignatureCategory]>) -> IdentityResolver {
    IdentityResolver(
        signature: { path in
            let cat = categories.get()[path] ?? .developerID
            return SignatureInfo(category: cat, teamID: cat == .apple ? nil : "TEAM",
                                 signingIdentifier: cat.isTrustedSigner ? path : nil, signerName: nil)
        },
        fileHash: { "h-" + $0 },
        isSealedSystemFile: { _ in false })
}

/// Suspends every summary until `open()` is called, so a test can act while the baseline awaits.
private final class GatedSink: AlertSink, @unchecked Sendable {
    let entered = Locked(false)
    private let gate = Locked<CheckedContinuation<Void, Never>?>(nil)
    func deliver(_ flag: FlagRecord) async {}
    func deliverSummary(title: String, body: String) async {
        await withCheckedContinuation { c in
            gate.set(c)
            entered.set(true)
        }
    }
    func open() { gate.mutate { $0?.resume(); $0 = nil } }
}

private struct Harness {
    let dir: String
    let home: String
    let root: String
    let dbURL: URL
    let store: Store
    let procs = FakeProcessSource()
    let categories = Locked<[String: SignatureCategory]>([:])
    let sink = RecordingSink()
    let provenance = FakeProvenance()
    let now = Locked(Date(timeIntervalSince1970: 1_800_000_000))
    let engine: MonitorEngine

    init(sinkOverride: (any AlertSink)? = nil) throws {
        dir = NSTemporaryDirectory() + "engine-" + UUID().uuidString
        home = dir + "/home"
        root = dir + "/root/"
        for d in [home, root, dir + "/bin"] {
            try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        }
        dbURL = URL(fileURLWithPath: dir + "/db/monitor.sqlite")
        store = try Store(url: dbURL)
        let scanner = PersistenceScanner(home: home, root: root)
        let clock = now
        engine = MonitorEngine(
            store: store, processes: procs, resolver: fakeResolver(categories), scanner: scanner,
            rules: AlertRules(devFolders: DevFolderMatcher(projectRoots: [], home: home)),
            sink: sinkOverride ?? sink, clock: { clock.get() }, onBattery: { false },
            appDirectories: [root + "Applications", home + "/Applications"],
            binDirectories: [dir + "/bin"], provenance: provenance)
    }

    func advance(_ s: TimeInterval) { now.mutate { $0 = $0.addingTimeInterval(s) } }

    func writePlist(_ name: String, program: String, extra: [String: Any] = [:]) throws {
        let path = home + "/Library/LaunchAgents/" + name
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        var dict: [String: Any] = ["Label": name, "ProgramArguments": [program], "RunAtLoad": true]
        dict.merge(extra) { $1 }
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        try data.write(to: URL(fileURLWithPath: path))
    }

    /// Runs raw SQL on a second connection to the same database.
    func count(_ sql: String) throws -> Int64 {
        let db = try SQLiteDB(path: dbURL.path)
        return try db.queryOne(sql) { $0.int(0) } ?? -1
    }

    func exec(_ sql: String) throws {
        try SQLiteDB(path: dbURL.path).exec(sql)
    }
}

private func reading(_ pid: Int32, _ billed: UInt64) -> EnergyReading {
    EnergyReading(pid: pid, billedEnergy: billed, cpuTimeNs: 0, wakeups: 0)
}

// MARK: Tests

@Suite struct MonitorEngineTests {
    @Test func baselineAlertsNothingAndMarksKnown() async throws {
        let h = try Harness()
        h.procs.add(10, "/Applications/Foo.app/Contents/MacOS/Foo")
        h.procs.add(11, "/tmp/unsigned-tool")
        h.categories.set(["/tmp/unsigned-tool": .unsigned])
        try h.writePlist("com.x.plist", program: "/usr/local/bin/x")

        await h.engine.runBaseline()

        let summaries = await h.sink.summaries
        let delivered = await h.sink.delivered
        #expect(summaries.count == 1)
        #expect(summaries.first?.title == "Baseline taken")
        #expect(delivered.isEmpty)
        #expect(try h.store.flags(includeReviewed: true).isEmpty)
        #expect(try h.store.setting("baselineComplete") == "1")
        #expect(try h.count("SELECT COUNT(*) FROM identities WHERE known = 0") == 0)
        #expect(try h.store.startupItems().allSatisfy { $0.known })

        // Seen again after baseline: still nothing, because everything is known.
        await h.engine.execTick()
        await h.engine.persistenceTick()
        #expect(await h.sink.delivered.isEmpty)
    }

    @Test func baselineInventoriesAppsAndBinsAndSummarises() async throws {
        let h = try Harness()
        let fm = FileManager.default
        // Processes: two third-party, one Apple.
        h.procs.add(10, "/opt/a")
        h.procs.add(11, "/opt/b")
        h.procs.add(12, "/usr/libexec/applething")
        h.categories.set(["/usr/libexec/applething": .apple])
        // One app in the system Applications folder.
        let app = h.root + "Applications/Foo.app/Contents"
        try fm.createDirectory(atPath: app + "/MacOS", withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Foo"], format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: app + "/Info.plist"))
        fm.createFile(atPath: app + "/MacOS/Foo", contents: Data("x".utf8), attributes: [.posixPermissions: 0o755])
        // An app without Info.plist is skipped.
        try fm.createDirectory(atPath: h.root + "Applications/Broken.app", withIntermediateDirectories: true)
        // One symlinked executable and one non-executable in the bin directory.
        try fm.createDirectory(atPath: h.dir + "/cellar", withIntermediateDirectories: true)
        fm.createFile(atPath: h.dir + "/cellar/tool", contents: Data("x".utf8), attributes: [.posixPermissions: 0o755])
        try fm.createSymbolicLink(atPath: h.dir + "/bin/tool", withDestinationPath: h.dir + "/cellar/tool")
        fm.createFile(atPath: h.dir + "/bin/README", contents: Data("x".utf8), attributes: [.posixPermissions: 0o644])
        // One startup item whose program is a process already counted.
        try h.writePlist("com.a.plist", program: "/opt/a")

        await h.engine.runBaseline()

        let s = await h.sink.summaries
        #expect(s.count == 1)
        #expect(s.first?.title == "Baseline taken")
        #expect(s.first?.body == "4 third-party programs, 1 startup items")
        let toolResolved = URL(fileURLWithPath: h.dir + "/cellar/tool").resolvingSymlinksInPath().path
        #expect(try h.count("SELECT COUNT(*) FROM identities WHERE path = '\(toolResolved)' AND known = 1") == 1)
        #expect(try h.count("SELECT COUNT(*) FROM identities WHERE path LIKE '%README'") == 0)
        #expect(try h.count("SELECT COUNT(*) FROM identities WHERE path LIKE '%/Foo.app/Contents/MacOS/Foo'") == 1)
    }

    @Test func newUnsignedProcessAfterBaselineAlertsOnce() async throws {
        let h = try Harness()
        h.procs.add(10, "/opt/a")
        await h.engine.runBaseline()

        h.procs.add(20, "/tmp/evil")
        h.categories.set(["/tmp/evil": .unsigned])
        await h.engine.execTick()
        await h.engine.execTick()

        let d = await h.sink.delivered
        #expect(d.count == 1)
        #expect(d.first?.title == "Unsigned program running")
        #expect(d.first?.reason == .unsignedProcess)
    }

    @Test func runningPIDsForIdentity() async throws {
        let h = try Harness()
        h.procs.add(10, "/opt/a")
        h.procs.add(11, "/opt/a")
        h.procs.add(12, "/opt/b")
        await h.engine.runBaseline()
        await h.engine.execTick()
        let idA = try h.count("SELECT id FROM identities WHERE path = '/opt/a'")
        #expect(await h.engine.runningPIDs(identityID: Int64(idA)).sorted() == [10, 11])
        #expect(await h.engine.runningPIDs(identityID: 999_999).isEmpty)
    }

    @Test func pidVanishingDuringTickIsSkipped() async throws {
        let h = try Harness()
        await h.engine.runBaseline()
        let before = try h.count("SELECT COUNT(*) FROM identities")

        h.procs.add(30, nil)
        await h.engine.execTick()
        #expect(try h.count("SELECT COUNT(*) FROM identities") == before)
        #expect(await h.sink.delivered.isEmpty)

        // The path lookup succeeds on a later tick: the pid is retried.
        h.procs.add(30, "/opt/late")
        await h.engine.execTick()
        #expect(try h.count("SELECT COUNT(*) FROM identities") == before + 1)
        #expect(await h.sink.delivered.map(\.title) == ["New program seen"])
    }

    @Test func pidReuseReResolves() async throws {
        let h = try Harness()
        h.procs.add(40, "/opt/a")
        await h.engine.runBaseline()

        h.procs.add(40, "/tmp/reused")
        h.categories.set(["/tmp/reused": .unsigned])
        await h.engine.execTick()

        #expect(try h.count("SELECT COUNT(*) FROM identities WHERE path = '/tmp/reused'") == 1)
        #expect(await h.sink.delivered.map(\.title) == ["Unsigned program running"])
    }

    @Test func newStartupPlistAlerts() async throws {
        let h = try Harness()
        await h.engine.runBaseline()

        try h.writePlist("com.new.plist", program: "/usr/local/bin/new")
        await h.engine.persistenceTick()
        await h.engine.persistenceTick()

        let d = await h.sink.delivered
        #expect(d.map(\.title) == ["New startup item"])
        #expect(d.first?.subjectStartupID != nil)
    }

    @Test func changedStartupItemAlertsOnce() async throws {
        let h = try Harness()
        try h.writePlist("com.x.plist", program: "/usr/local/bin/x")
        await h.engine.runBaseline()

        try h.writePlist("com.x.plist", program: "/usr/local/bin/x", extra: ["KeepAlive": true])
        await h.engine.persistenceTick()
        await h.engine.persistenceTick()

        #expect(await h.sink.delivered.map(\.title) == ["Startup item changed"])
    }

    @Test func energyTickRecordsScores() async throws {
        let h = try Harness()
        h.procs.add(50, "/Applications/Foo.app/Contents/MacOS/Foo")
        await h.engine.runBaseline()
        let start = h.now.get()

        h.procs.readings.set([50: reading(50, 1_000_000_000)])
        await h.engine.energyTick()
        h.advance(60)
        h.procs.readings.set([50: reading(50, 3_000_000_000)])
        await h.engine.energyTick()

        let rows = try h.store.energyReport(since: start, now: h.now.get())
        #expect(rows.map(\.groupName) == ["Foo"])
        #expect(rows.first?.total == 2000)
    }

    @Test func topPowerOnlyWhenRusageFails() async throws {
        let h = try Harness()
        h.procs.add(60, "/opt/a")
        h.procs.add(61, "/opt/b")
        await h.engine.runBaseline()

        h.procs.readings.set([60: reading(60, 1), 61: reading(61, 1)])
        await h.engine.energyTick()
        h.advance(60)
        h.procs.readings.set([60: reading(60, 2), 61: reading(61, 2)])
        await h.engine.energyTick()
        #expect(h.procs.topCalls.get() == 0)

        h.advance(60)
        h.procs.readings.set([60: reading(60, 3)])
        h.procs.topPowerTable.set([61: 1.5, 999: 9])
        await h.engine.energyTick()
        #expect(h.procs.topCalls.get() == 1)
    }

    @Test func storeErrorDoesNotCrashTick() async throws {
        let h = try Harness()
        await h.engine.runBaseline()
        try h.exec("DROP TABLE flags")

        h.procs.add(70, "/tmp/one")
        h.procs.add(71, "/tmp/two")
        h.categories.set(["/tmp/one": .unsigned, "/tmp/two": .unsigned])
        await h.engine.execTick()

        // Both identities are stored even though flagging each of them failed.
        #expect(try h.count("SELECT COUNT(*) FROM identities WHERE path IN ('/tmp/one', '/tmp/two')") == 2)
        #expect(await h.sink.delivered.isEmpty)
        await h.engine.persistenceTick()
        await h.engine.energyTick()
    }

    @Test func startTakesBaselineOnceAndStopCleansUp() async throws {
        let h = try Harness()
        try h.writePlist("com.x.plist", program: "/usr/local/bin/x")  // gives FSEvents a directory to watch
        await h.engine.start()
        await h.engine.start()  // second call is a no-op
        await h.engine.stop()
        #expect(await h.sink.summaries.count == 1)
        #expect(try h.store.setting("baselineComplete") == "1")
    }

    @Test func startAppliesSavedProjectRoots() async throws {
        let h = try Harness()
        let root = h.dir + "/projects"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try h.store.setSetting("projectRoots", "[\"\(root)\"]")
        await h.engine.runBaseline()
        await h.engine.start()
        await h.engine.stop()

        let tool = root + "/x/.build/tool"
        h.categories.set([tool: .adHoc])
        h.procs.add(85, tool)
        await h.engine.execTick()
        #expect(await h.sink.delivered.isEmpty)
    }

    @Test func sameInterpreterNewScriptReResolves() async throws {
        let h = try Harness()
        h.categories.set(["/bin/bash": .apple, "/tmp/evil.sh": .unsigned, "/private/tmp/evil.sh": .unsigned])
        h.procs.add(90, "/bin/bash")
        h.procs.args.set([90: ["bash"]])
        await h.engine.runBaseline()
        await h.engine.execTick()
        #expect(await h.sink.delivered.isEmpty)

        // Same pid, same path: the shell exec'd a script.
        h.procs.args.set([90: ["bash", "/tmp/evil.sh"]])
        await h.engine.execTick()
        await h.engine.execTick()
        #expect(await h.sink.delivered.map(\.title) == ["Unsigned program running"])
    }

    @Test func pidReuseSameBinaryDetectedByStartTime() async throws {
        let h = try Harness()
        h.procs.add(95, "/opt/shared")
        h.procs.starts.set([95: 100])
        await h.engine.runBaseline()
        let first = try h.count("SELECT COUNT(*) FROM identities WHERE path = '/opt/shared'")
        #expect(first == 1)

        // The binary's file hash changes between runs (e.g. rebuilt); same path, new process.
        h.categories.set(["/opt/shared": .unsigned])
        h.procs.starts.set([95: 200])
        await h.engine.execTick()
        #expect(await h.sink.delivered.map(\.title) == ["Unsigned program running"])

        // Same start time again: no further resolution, no further alert.
        await h.engine.execTick()
        #expect(await h.sink.delivered.count == 1)
    }

    @Test func topPowerThrottledTo5Minutes() async throws {
        let h = try Harness()
        h.procs.add(60, "/opt/a")
        h.procs.add(61, "/opt/b")  // rusage always fails for this one
        await h.engine.runBaseline()

        var calls: [Int] = []
        for (i, t) in [0.0, 60, 120, 360].enumerated() {
            if i > 0 { h.advance(t - [0.0, 60, 120, 360][i - 1]) }
            h.procs.readings.set([60: reading(60, UInt64(i + 1))])
            await h.engine.energyTick()
            calls.append(h.procs.topCalls.get())
        }
        #expect(calls == [0, 1, 1, 2])
    }

    @Test func reloadSettingsUsesProjectRoots() async throws {
        let h = try Harness()
        await h.engine.runBaseline()
        let devTool1 = h.home + "/code/proj/.build/debug/tool1"
        let devTool2 = h.home + "/code/proj/.build/debug/tool2"
        h.categories.set([devTool1: .adHoc, devTool2: .adHoc])

        // Without project roots, an ad-hoc build alerts.
        h.procs.add(80, devTool1)
        await h.engine.execTick()
        #expect(await h.sink.delivered.count == 1)

        try h.store.setSetting("projectRoots", "[\"\(h.home)/code\"]")
        await h.engine.reloadSettings()
        h.procs.add(81, devTool2)
        await h.engine.execTick()
        #expect(await h.sink.delivered.count == 1)
    }

    @Test func newIdentityCapturesProvenanceOnce() async throws {
        let h = try Harness()
        h.procs.add(10, "/opt/a")
        await h.engine.runBaseline()
        #expect(h.provenance.calls.get().map(\.path) == ["/opt/a"])
        #expect(h.provenance.calls.get().first?.pid == 10)

        await h.engine.execTick()  // already known: no capture
        #expect(h.provenance.calls.get().count == 1)

        h.procs.add(20, "/opt/b")
        h.procs.add(21, "/opt/b")  // second process, same identity
        await h.engine.execTick()
        await h.engine.execTick()
        let calls = h.provenance.calls.get()
        #expect(calls.count == 2)
        #expect(calls.last?.path == "/opt/b")

        let id = try h.count("SELECT id FROM identities WHERE path = '/opt/b'")
        #expect(try h.store.provenance(identityID: id)?.capturedAt == h.now.get())
        #expect(try h.count("SELECT COUNT(*) FROM provenance") == 2)
        #expect(h.provenance.onDemandCalls.get() == 0)
    }

    @Test func startupProgramWithoutPidCapturesWithNilPid() async throws {
        let h = try Harness()
        await h.engine.runBaseline()
        try h.writePlist("com.y.plist", program: "/usr/local/bin/y")
        await h.engine.persistenceTick()
        let calls = h.provenance.calls.get()
        #expect(calls.count == 1)
        #expect(calls.first?.path == "/usr/local/bin/y" && calls.first?.pid == nil)
    }

    @Test func flagDetailIncludesOriginLine() async throws {
        let h = try Harness()
        await h.engine.runBaseline()
        h.provenance.result.mutate {
            $0.parentChain = [ParentLink(pid: 3, path: "/bin/zsh", name: "zsh"), ParentLink(pid: 2, path: nil, name: "Terminal")]
        }
        h.procs.add(20, "/tmp/evil")
        h.categories.set(["/tmp/evil": .unsigned])
        await h.engine.execTick()

        let d = try #require(await h.sink.delivered.first)
        #expect(d.detail.hasSuffix("\nStarted by Terminal → zsh"))
        #expect(try h.store.flags(includeReviewed: true).first?.detail == d.detail)
    }

    @Test func flagDetailWithoutOriginIsUnchanged() async throws {
        let h = try Harness()
        await h.engine.runBaseline()
        h.procs.add(20, "/tmp/evil")
        h.categories.set(["/tmp/evil": .unsigned])
        await h.engine.execTick()
        let d = try #require(await h.sink.delivered.first)
        #expect(d.detail.split(separator: "\n", omittingEmptySubsequences: false).count == 2)
    }

    @Test func reAddedStartupItemWithNewContentAlertsAgain() async throws {
        let h = try Harness()
        await h.engine.runBaseline()
        let plist = h.home + "/Library/LaunchAgents/com.re.plist"

        try h.writePlist("com.re.plist", program: "/usr/local/bin/re")
        await h.engine.persistenceTick()
        let first = try #require(await h.sink.delivered.first)
        // The user marks it known, as the Flagged tab does.
        try h.store.markStartupItemKnown(id: try #require(first.subjectStartupID))
        try h.store.setReviewed(flagID: first.id)

        // Removed, then re-added at the same path with the same content: already reviewed, no new alert.
        try FileManager.default.removeItem(atPath: plist)
        await h.engine.persistenceTick()
        try h.writePlist("com.re.plist", program: "/usr/local/bin/re")
        await h.engine.persistenceTick()
        #expect(await h.sink.delivered.count == 1)

        // Removed, then re-added with different content: alerts again.
        try FileManager.default.removeItem(atPath: plist)
        await h.engine.persistenceTick()
        try h.writePlist("com.re.plist", program: "/tmp/payload")
        await h.engine.persistenceTick()
        await h.engine.persistenceTick()
        #expect(await h.sink.delivered.map(\.title) == ["New startup item", "New startup item"])
    }

    @Test func zeroEnergySamplesAreNotStored() async throws {
        let h = try Harness()
        h.procs.add(50, "/opt/idle")
        h.procs.add(51, "/opt/busy")
        await h.engine.runBaseline()

        h.procs.readings.set([50: reading(50, 1_000), 51: reading(51, 1_000)])
        await h.engine.energyTick()
        h.advance(60)
        h.procs.readings.set([50: reading(50, 1_000), 51: reading(51, 5_000)])
        await h.engine.energyTick()

        #expect(try h.count("SELECT COUNT(*) FROM samples") == 1)
        #expect(try h.count("SELECT COUNT(*) FROM samples s JOIN identities i ON i.id = s.identity_id WHERE i.path = '/opt/busy'") == 1)
    }

    @Test func startupItemFlagIncludesProgramOrigin() async throws {
        let h = try Harness()
        await h.engine.runBaseline()
        h.provenance.result.mutate {
            $0.parentChain = [ParentLink(pid: 3, path: "/bin/zsh", name: "zsh"), ParentLink(pid: 2, path: nil, name: "Terminal")]
        }
        try h.writePlist("com.o.plist", program: "/usr/local/bin/o")
        await h.engine.persistenceTick()

        let d = try #require(await h.sink.delivered.first)
        #expect(d.title == "New startup item")
        #expect(d.detail.hasSuffix("\nStarted by Terminal → zsh"))
        #expect(d.detail.split(separator: "\n").count == 3)
    }

    @Test func stopDuringBaselineThenRestartLaunchesOneLoopSet() async throws {
        let gated = GatedSink()
        let h = try Harness(sinkOverride: gated)
        let first = Task { await h.engine.start() }
        while !gated.entered.get() { try await Task.sleep(for: .milliseconds(5)) }

        await h.engine.stop()
        await h.engine.start()  // baseline already recorded: launches the loops at once
        #expect(await h.engine.loopSetsLaunched == 1)

        gated.open()
        await first.value  // the first start() must not launch a second set
        #expect(await h.engine.loopSetsLaunched == 1)
        await h.engine.stop()
    }

    /// Onboarding only suggests folders: start() never writes projectRoots, so nothing is muted by default.
    @Test func startDoesNotSeedProjectRoots() async throws {
        let h = try Harness()
        try FileManager.default.createDirectory(atPath: h.home + "/Developer/app/.build", withIntermediateDirectories: true)
        await h.engine.start()
        await h.engine.stop()
        #expect(try h.store.setting("projectRoots") == nil)

        let tool = h.home + "/Developer/app/.build/tool"
        h.categories.set([tool: .adHoc])
        h.procs.add(85, tool)
        await h.engine.execTick()
        #expect(await h.sink.delivered.map(\.title) == ["Unsigned program running"])
    }

    @Test func startKeepsExplicitlyEmptyProjectRoots() async throws {
        let h = try Harness()
        try FileManager.default.createDirectory(atPath: h.home + "/Developer", withIntermediateDirectories: true)
        try h.store.setSetting("projectRoots", "[]")
        await h.engine.start()
        await h.engine.stop()
        #expect(try h.store.setting("projectRoots") == "[]")
    }

    @Test func launchAgentsFolderCreatedAfterStartIsWatched() async throws {
        let h = try Harness()
        #expect(!FileManager.default.fileExists(atPath: h.home + "/Library/LaunchAgents"))
        await h.engine.start()
        try await Task.sleep(for: .milliseconds(500))  // let the first scheduled scan finish

        try h.writePlist("com.late.plist", program: "/usr/local/bin/late")
        let deadline = Date().addingTimeInterval(15)
        while await h.sink.delivered.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        await h.engine.stop()
        #expect(await h.sink.delivered.map(\.title) == ["New startup item"])
    }
}

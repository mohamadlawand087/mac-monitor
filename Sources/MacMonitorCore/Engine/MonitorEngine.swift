import Foundation
import CoreServices
import os

public protocol AlertSink: Sendable {
    func deliver(_ flag: FlagRecord) async
    func deliverSummary(title: String, body: String) async
}

private let log = Logger(subsystem: "com.macmonitor.app", category: "engine")

/// Wires the process source, identity resolver, persistence scanner, alert rules and store together.
/// The ticks are public so tests drive them directly; `start()` only schedules them.
public actor MonitorEngine {
    private let store: Store
    private let processes: any ProcessSource
    private let resolver: IdentityResolver
    private let scanner: PersistenceScanner
    private var rules: AlertRules
    private let sink: any AlertSink
    private let clock: @Sendable () -> Date
    private let onBattery: @Sendable () -> Bool
    private let appDirectories: [String]
    private let binDirectories: [String]
    private let provenance: any ProvenanceSource

    private var baselineComplete: Bool
    private var pidIdentity: [Int32: Int64] = [:]
    private var pidPath: [Int32: String] = [:]
    private var pidStart: [Int32: UInt64] = [:]
    private var pidArgs: [Int32: [String]] = [:]  // interpreters only
    private var lastReadings: [Int32: EnergyReading] = [:]
    private var lastEnergyTick: Date?
    private var lastTopRun: Date?
    private static let topMinInterval: TimeInterval = 300

    private var started = false
    /// Bumped by every start() and stop(), so a start() suspended in its baseline can tell that it
    /// was superseded and must not launch loops.
    private var generation: UInt64 = 0
    private var loops: [Task<Void, Never>] = []
    /// Loop sets launched so far; for tests.
    private(set) var loopSetsLaunched = 0
    private var watcher: FSEventsWatcher?

    public init(store: Store, processes: any ProcessSource, resolver: IdentityResolver, scanner: PersistenceScanner,
                rules: AlertRules, sink: any AlertSink, clock: @escaping @Sendable () -> Date = Date.init,
                onBattery: @escaping @Sendable () -> Bool = PowerSource.isOnBattery,
                appDirectories: [String] = ["/Applications", NSHomeDirectory() + "/Applications"],
                binDirectories: [String] = ["/opt/homebrew/bin", "/usr/local/bin"],
                provenance: any ProvenanceSource) {
        self.store = store
        self.processes = processes
        self.resolver = resolver
        self.scanner = scanner
        self.rules = rules
        self.sink = sink
        self.clock = clock
        self.onBattery = onBattery
        self.appDirectories = appDirectories
        self.binDirectories = binDirectories
        self.provenance = provenance
        self.baselineComplete = (try? store.setting("baselineComplete")) == "1"
    }

    deinit {
        for t in loops { t.cancel() }
        watcher?.invalidate()
    }

    // MARK: Lifecycle

    /// Seeds the project folders on first launch, takes the baseline if it has never completed, then
    /// schedules every loop and the FSEvents watcher.
    public func start() async {
        guard !started else { return }
        started = true
        generation &+= 1
        let myGeneration = generation
        do {
            try ProjectRoots.seedIfUnset(store: store, home: scanner.home)
        } catch {
            log.error("seeding projectRoots failed: \(String(describing: error), privacy: .public)")
        }
        reloadSettings()
        baselineComplete = (try? store.setting("baselineComplete")) == "1"
        if !baselineComplete { await runBaseline() }
        // stop() ran during the baseline, possibly followed by another start() that owns the loops now.
        guard started, generation == myGeneration else { return }

        for t in loops { t.cancel() }
        loopSetsLaunched += 1
        loops = [
            loop(every: { _ in 3 }) { await $0.execTick() },
            loop(every: { await $0.energyInterval() }) { await $0.energyTick() },
            loop(every: { _ in 600 }) { await $0.persistenceTick() },
            loop(every: { _ in 3600 }) { await $0.rollup() },
        ]

        // FSEvents matches by path, so folders that don't exist yet (a fresh account has no
        // ~/Library/LaunchAgents) are watched too, and their creation is reported.
        let dirs = (scanner.watchedDirectories + appDirectories).map(FSEventsWatcher.canonicalPath)
        watcher?.invalidate()
        watcher = FSEventsWatcher(paths: dirs) { [weak self] in
            guard let self else { return }
            Task { await self.persistenceTick() }
        }
    }

    public func stop() {
        started = false
        generation &+= 1
        for t in loops { t.cancel() }
        loops = []
        watcher?.invalidate()
        watcher = nil
    }

    /// Runs `body` now, then again after every `interval` seconds, until cancelled or the engine is gone.
    private func loop(every interval: @escaping @Sendable (MonitorEngine) async -> TimeInterval,
                      _ body: @escaping @Sendable (MonitorEngine) async -> Void) -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled {
                let seconds: TimeInterval
                do {
                    guard let engine = self else { return }
                    await body(engine)
                    seconds = await interval(engine)
                }
                guard !Task.isCancelled else { return }
                // ~10% slack (at least 0.3 s) lets the system coalesce these wakeups with others.
                try? await Task.sleep(for: .seconds(seconds), tolerance: .seconds(max(0.3, seconds * 0.1)))
            }
        }
    }

    // MARK: Settings

    /// Rebuilds the dev-folder matcher from the `projectRoots` setting (a JSON array of paths).
    /// On a store or decode error the current rules are kept.
    public func reloadSettings() {
        do {
            var roots: [String] = []
            if let json = try store.setting("projectRoots") {
                roots = try JSONDecoder().decode([String].self, from: Data(json.utf8))
            }
            rules = AlertRules(devFolders: DevFolderMatcher(projectRoots: roots, home: scanner.home))
        } catch {
            log.error("reloadSettings failed: \(String(describing: error), privacy: .public)")
        }
    }

    private func energyInterval() -> TimeInterval {
        if let s = try? store.setting("sampleIntervalSeconds"), let v = Double(s), v > 0 { return v }
        return onBattery() ? 120 : 60
    }

    // MARK: Ticks

    public func execTick() async {
        let now = clock()
        let pids = Set(processes.allPIDs())
        for pid in pidIdentity.keys where !pids.contains(pid) { forget(pid) }

        var pending: [FlagRecord] = []
        for pid in pids.sorted() {
            // A nil path means the pid vanished or is unreadable: leave it unmapped so a later tick retries.
            guard let path = processes.executablePath(pid: pid) else { continue }
            if pidIdentity[pid] != nil {
                if !isStale(pid: pid, path: path) { continue }
                forget(pid)  // pid reused, or the same binary now runs something else
            }
            do {
                let rec = try trackProcess(pid: pid, path: path, at: now, baseline: false)
                guard let d = rules.evaluate(process: rec, baselineComplete: baselineComplete) else { continue }
                var detail = d.detail
                if let origin = originLine(identityID: rec.id, at: now) { detail += "\n" + origin }
                if let flag = try store.addFlag(reason: d.reason, title: d.title, detail: detail,
                                                identityID: rec.id, startupID: nil, dedupKey: nil, at: now) {
                    pending.append(flag)
                }
            } catch {
                log.error("execTick pid \(pid): \(String(describing: error), privacy: .public)")
            }
        }
        for flag in pending { await sink.deliver(flag) }
    }

    public func energyTick() async {
        let now = clock()
        let map = pidIdentity
        var current: [Int32: EnergyReading] = [:]
        var failed: [Int32] = []
        for pid in map.keys {
            if let r = processes.energy(pid: pid) { current[pid] = r } else { failed.append(pid) }
        }
        let previous = lastReadings
        let lastTick = lastEnergyTick
        lastReadings = current
        lastEnergyTick = now
        guard let lastTick else { return }  // first tick only records readings

        var fallback: [Int32: Double] = [:]
        // Root daemons always fail rusage, so throttle top (~2 s of CPU) to once per 5 minutes.
        if !failed.isEmpty, lastTopRun.map({ now.timeIntervalSince($0) >= Self.topMinInterval }) ?? true {
            lastTopRun = now
            // Keep it off the actor.
            let source = processes
            let all = await Task.detached { source.topPower() }.value
            for pid in failed { if let p = all[pid] { fallback[pid] = p } }
        }
        let scores = EnergyMath.scores(previous: previous, current: current, topFallback: fallback,
                                       elapsed: now.timeIntervalSince(lastTick), expected: energyInterval())
        var perIdentity: [Int64: Double] = [:]
        for (pid, score) in scores {
            if let id = map[pid] { perIdentity[id, default: 0] += score }
        }
        guard !perIdentity.isEmpty else { return }
        do {
            try store.recordEnergy(perIdentity.map { (identityID: $0.key, score: $0.value) }, at: now)
        } catch {
            log.error("energyTick: \(String(describing: error), privacy: .public)")
        }
    }

    public func persistenceTick() async {
        let now = clock()
        let items = scanner.scan()
        var known: [String: Bool] = [:]
        do {
            for r in try store.startupItems() { known[r.item.plistPath] = r.known }
        } catch {
            log.error("persistenceTick startupItems: \(String(describing: error), privacy: .public)")
        }

        var pending: [FlagRecord] = []
        for item in items {
            do {
                let identityID = try programIdentity(of: item, at: now, baseline: false)?.id
                let change = try store.upsertStartupItem(item, identityID: identityID, seenAt: now, baseline: false)
                guard let d = rules.evaluate(startup: item, change: change, known: known[item.plistPath] ?? false,
                                             baselineComplete: baselineComplete) else { continue }
                // Keyed by content for new items too: a plist removed and re-added at a flagged path with
                // different content alerts again; the same content already flagged stays deduplicated.
                let dedupKey = item.contentHash
                var detail = d.detail
                if let identityID, let origin = originLine(identityID: identityID, at: now) { detail += "\n" + origin }
                if let flag = try store.addFlag(reason: d.reason, title: d.title, detail: detail,
                                                identityID: nil, startupID: change.id, dedupKey: dedupKey, at: now) {
                    pending.append(flag)
                }
            } catch {
                log.error("persistenceTick \(item.plistPath, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        markRemoved(items, at: now)
        for flag in pending { await sink.deliver(flag) }
    }

    private func rollup() {
        do {
            try store.rollupAndPrune(now: clock())
        } catch {
            log.error("rollupAndPrune: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: Baseline

    /// Records everything present now as known, without alerting, then sends one summary.
    public func runBaseline() async {
        let now = clock()
        var categories: [Int64: SignatureCategory] = [:]

        for pid in processes.allPIDs().sorted() {
            guard let path = processes.executablePath(pid: pid) else { continue }
            do {
                let rec = try trackProcess(pid: pid, path: path, at: now, baseline: true)
                categories[rec.id] = rec.identity.category
            } catch {
                log.error("baseline pid \(pid): \(String(describing: error), privacy: .public)")
            }
        }

        for path in installedExecutables() {
            do {
                let rec = try upsert(resolver.resolve(path: path, arguments: [path]), at: now, baseline: true)
                categories[rec.id] = rec.identity.category
            } catch {
                log.error("baseline \(path, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }

        let items = scanner.scan()
        for item in items {
            do {
                let rec = try programIdentity(of: item, at: now, baseline: true)
                if let rec { categories[rec.id] = rec.identity.category }
                let change = try store.upsertStartupItem(item, identityID: rec?.id, seenAt: now, baseline: true)
                try store.markStartupItemKnown(id: change.id)
            } catch {
                log.error("baseline \(item.plistPath, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        markRemoved(items, at: now)

        do {
            try store.setSetting("baselineComplete", "1")
        } catch {
            log.error("baseline not recorded: \(String(describing: error), privacy: .public)")
            return
        }
        baselineComplete = true
        // Identities, not app bundles: helpers, command-line tools and scripts each count once.
        let thirdParty = categories.values.filter { $0 != .apple }.count
        await sink.deliverSummary(title: "Baseline taken",
                                  body: "\(thirdParty) third-party programs, \(items.count) startup items")
    }

    /// Main executables of `.app` bundles directly in the app directories, and executables
    /// (symlinks resolved) directly in the bin directories.
    private func installedExecutables() -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        var seen: Set<String> = []
        func add(_ p: String) { if seen.insert(p).inserted { out.append(p) } }

        for dir in appDirectories {
            for name in ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).sorted() where name.hasSuffix(".app") {
                let contents = dir + "/" + name + "/Contents"
                guard let data = fm.contents(atPath: contents + "/Info.plist"),
                      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
                      let exe = (plist as? [String: Any])?["CFBundleExecutable"] as? String,
                      !exe.isEmpty, !exe.contains("/") else { continue }
                let path = contents + "/MacOS/" + exe
                if fm.isExecutableFile(atPath: path) { add(path) }
            }
        }
        for dir in binDirectories {
            for name in ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).sorted() {
                let resolved = URL(fileURLWithPath: dir + "/" + name).resolvingSymlinksInPath().path
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: resolved, isDirectory: &isDir), !isDir.boolValue,
                      fm.isExecutableFile(atPath: resolved) else { continue }
                add(resolved)
            }
        }
        return out
    }

    // MARK: Helpers

    private func forget(_ pid: Int32) {
        pidIdentity[pid] = nil
        pidPath[pid] = nil
        pidStart[pid] = nil
        pidArgs[pid] = nil
        lastReadings[pid] = nil
    }

    private static func isInterpreter(_ path: String) -> Bool {
        IdentityResolver.isInterpreter((path as NSString).lastPathComponent)
    }

    /// True when a mapped pid no longer runs what it was resolved as: a different executable path,
    /// a different start time (pid reuse), or, for interpreters, different arguments (a new script).
    private func isStale(pid: Int32, path: String) -> Bool {
        if pidPath[pid] != path { return true }
        if let start = processes.startTime(pid: pid) {
            if let cached = pidStart[pid], cached != start { return true }
            pidStart[pid] = start
        }
        if Self.isInterpreter(path), let args = processes.arguments(pid: pid), args != pidArgs[pid] { return true }
        return false
    }

    private func trackProcess(pid: Int32, path: String, at now: Date, baseline: Bool) throws -> IdentityRecord {
        let start = processes.startTime(pid: pid)
        let rawArgs = processes.arguments(pid: pid)
        let rec = try upsert(resolver.resolve(path: path, arguments: rawArgs ?? [path]), at: now, baseline: baseline,
                             pid: pid)
        pidIdentity[pid] = rec.id
        pidPath[pid] = path
        pidStart[pid] = start
        if Self.isInterpreter(path) { pidArgs[pid] = rawArgs }
        return rec
    }

    /// Upserts an identity; during the baseline an identity that already existed is also marked known.
    /// A newly seen identity gets its provenance captured, synchronously, before anything else can run.
    private func upsert(_ identity: Identity, at now: Date, baseline: Bool, pid: Int32? = nil) throws -> IdentityRecord {
        var rec = try store.upsertIdentity(identity, seenAt: now, baseline: baseline)
        if rec.isNew { captureProvenance(of: rec, pid: pid, at: now) }
        if baseline && !rec.known {
            try store.markKnown(identityID: rec.id)
            rec.known = true
        }
        return rec
    }

    /// Captures from the script for script identities, otherwise the executable. A failed save is
    /// logged, not thrown: losing provenance must not stop the identity from being tracked or flagged.
    private func captureProvenance(of rec: IdentityRecord, pid: Int32?, at now: Date) {
        let captured = provenance.capture(path: rec.identity.scriptPath ?? rec.identity.path, pid: pid, now: now)
        do {
            try store.saveProvenance(identityID: rec.id, captured)
        } catch {
            log.error("saveProvenance \(rec.id): \(String(describing: error), privacy: .public)")
        }
    }

    private func originLine(identityID: Int64, at now: Date) -> String? {
        do {
            return try store.provenance(identityID: identityID).flatMap { OriginSummary.line($0, now: now) }
        } catch {
            log.error("provenance \(identityID): \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// The identity of a startup item's program, when the program is an absolute path.
    private func programIdentity(of item: StartupItem, at now: Date, baseline: Bool) throws -> IdentityRecord? {
        guard let program = item.program, program.hasPrefix("/") else { return nil }
        return try upsert(resolver.resolve(path: program, arguments: item.arguments.isEmpty ? [program] : item.arguments),
                          at: now, baseline: baseline)
    }

    private func markRemoved(_ items: [StartupItem], at now: Date) {
        do {
            _ = try store.markRemovedStartupItems(present: Set(items.map(\.plistPath)), at: now)
        } catch {
            log.error("markRemovedStartupItems: \(String(describing: error), privacy: .public)")
        }
    }
}

private extension StartupChange {
    var id: Int64 {
        switch self {
        case .new(let id), .changed(let id), .unchanged(let id): return id
        }
    }
}

/// FSEvents stream on a private serial queue. Calls `onChange` once per burst, `debounce` seconds after the last event.
/// The stream retains this object until `invalidate()`.
private final class FSEventsWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.macmonitor.app.fsevents")
    private let onChange: @Sendable () -> Void
    private let debounce: TimeInterval
    // Both are touched only on `queue` once the stream is running.
    private var stream: FSEventStreamRef?
    private var pending: DispatchWorkItem?

    /// FSEvents reports real paths, and cannot resolve symlinks in a path that doesn't exist yet,
    /// so resolve the longest existing ancestor and append the rest.
    static func canonicalPath(_ path: String) -> String {
        var head = path
        var tail: [String] = []
        while !head.isEmpty, head != "/" {
            if let real = realpath(head, nil) {
                defer { free(real) }
                return ([String(cString: real)] + tail.reversed()).joined(separator: "/")
            }
            tail.append((head as NSString).lastPathComponent)
            head = (head as NSString).deletingLastPathComponent
        }
        return path
    }

    init?(paths: [String], debounce: TimeInterval = 2, onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
        self.debounce = debounce
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<FSEventsWatcher>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                guard let info else { return }
                Unmanaged<FSEventsWatcher>.fromOpaque(info).release()
            },
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<FSEventsWatcher>.fromOpaque(info).takeUnretainedValue().eventsArrived()
        }
        guard let s = FSEventStreamCreate(kCFAllocatorDefault, callback, &context, paths as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)) else { return nil }
        FSEventStreamSetDispatchQueue(s, queue)
        guard FSEventStreamStart(s) else {
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            return nil
        }
        stream = s
    }

    private func eventsArrived() {
        pending?.cancel()
        let item = DispatchWorkItem(block: onChange)
        pending = item
        queue.asyncAfter(deadline: .now() + debounce, execute: item)
    }

    func invalidate() {
        queue.sync {
            pending?.cancel()
            pending = nil
            guard let s = stream else { return }
            stream = nil
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
        }
    }
}

# Mac Monitor Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A menu bar Mac app that ranks battery drain by app, flags unrecognised processes and startup items with notifications, starts at login, and ships as a notarized Homebrew cask.

**Architecture:** All logic lives in a SwiftPM library `MacMonitorCore` (pure, unit-tested with `swift test`; system access behind small protocols). A thin SwiftUI app target `MacMonitor` (generated Xcode project via XcodeGen from `project.yml`) hosts the menu bar UI, notifications and login item, and drives a `MonitorEngine` actor from the core.

**Tech Stack:** Swift 6.4 (language mode 6), SwiftUI MenuBarExtra, Swift Charts, Swift Testing, SQLite3 C API, Security.framework (SecStaticCode), libproc, IOKit power sources, FSEvents, UserNotifications, ServiceManagement, XcodeGen (dev tool only), notarytool.

**Spec:** `docs/superpowers/specs/2026-12-09-mac-monitor-design.md`

## Global Constraints

- Every build/test command runs with `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` (xcode-select points at CLT).
- Minimum macOS 14.0. Apple silicon primary; build universal is not required.
- App is unsandboxed, hardened runtime ON, `LSUIElement = YES`.
- No third-party runtime dependencies. XcodeGen is a dev-time tool (`brew install xcodegen`); `MacMonitor.xcodeproj` is generated and git-ignored.
- Bundle id `com.macmonitor.app` (owner may change before first release).
- Data dir: `~/Library/Application Support/MacMonitor/monitor.sqlite`.
- Intervals: exec watcher 3 s; energy sampler 60 s on AC, 120 s on battery; persistence rescan 10 min + FSEvents.
- Retention: raw samples 48 h, then hourly rollups; delete everything older than 30 days.
- No sudo, no network calls, no telemetry. Credentials never committed.
- Tests: Swift Testing (`import Testing`, `@Test`, `#expect`).

## Review Focus

1. **Process vanishes or pid is reused mid-resolution** — path/args/energy lookups return nil; the process is skipped that cycle, never stored with an empty path or wrong identity. (Task 5 test `skipsProcessThatExitsBetweenListAndLookup`.)
2. **Binary deleted or replaced after launch** (updaters do this) — identity falls back to path-only with category `.unsigned`-style "missing" marker instead of crashing on hash. (Task 2 test `missingBinaryYieldsPathOnlyIdentity`.)
3. **Malformed, binary-format, or program-less launchd plists** — parsed when possible (binary plists are valid), recorded with `program == nil` otherwise; scanner never throws for one bad file. (Task 6 tests `parsesBinaryPlist`, `garbageFileIsSkippedNotThrown`.)
4. **Sleep/wake gaps** — an energy interval longer than 3× the expected interval is discarded, so a lid-open doesn't produce a giant fake spike. (Task 5 test `discardsDeltaAcrossSleepGap`.)
5. **Corrupt or unopenable database at login** — the store moves the bad file aside (`monitor.sqlite.corrupt-<timestamp>`) and starts fresh instead of crash-looping. (Task 4 test `corruptDatabaseIsMovedAsideAndRecreated`.)

---

## File Structure

```
Package.swift                         SwiftPM: library MacMonitorCore + test target
project.yml                           XcodeGen spec for the app target
Sources/MacMonitorCore/
  Models.swift                        SignatureCategory, Identity, IdentityKind, EnergyReading, StartupItem, Flag types
  Identity/ProcArgs.swift             KERN_PROCARGS2 buffer parser
  Identity/IdentityResolver.swift     path+args+signature → Identity; interpreter handling; app-bundle grouping
  Identity/SignatureInspector.swift   protocol + SecStaticCode implementation
  Identity/DevFolderMatcher.swift     "dev build" path matching
  Store/SQLite.swift                  minimal SQLite3 wrapper
  Store/Store.swift                   schema, migrations, all queries
  Process/ProcessSource.swift         protocol + libproc implementation
  Process/TopParser.swift             `top` POWER fallback parser
  Process/EnergyMath.swift            reading deltas → per-interval scores
  Persistence/LaunchPlistParser.swift plist → StartupItem
  Persistence/PersistenceScanner.swift locations list + scan
  Alerts/AlertRules.swift             pure rule evaluation
  Engine/MonitorEngine.swift          actor: timers, baseline, wiring
  Engine/PowerSource.swift            AC vs battery
Tests/MacMonitorCoreTests/            one test file per source file above
MacMonitor/                           app target
  MacMonitorApp.swift  AppModel.swift  Notifier.swift  LoginItem.swift
  Views/MenuContent.swift  Views/Dashboard.swift  Views/EnergyTab.swift
  Views/FlaggedTab.swift  Views/StartupTab.swift  Views/SettingsTab.swift
  Info.plist  MacMonitor.entitlements
scripts/release.sh
packaging/mac-monitor.rb.template
README.md  .gitignore
```

---

### Task 1: Repository and build skeleton

**Files:**
- Create: `.gitignore`, `Package.swift`, `project.yml`, `Sources/MacMonitorCore/Models.swift`, `Tests/MacMonitorCoreTests/ModelsTests.swift`, `MacMonitor/MacMonitorApp.swift`, `MacMonitor/Info.plist`, `MacMonitor/MacMonitor.entitlements`, `README.md`

**Interfaces:**
- Produces (in `Models.swift`, all `public`, `Sendable`, `Codable`, `Hashable`):
  - `enum SignatureCategory: String { case apple, appStore, developerID, adHoc, unsigned, invalid, missing }` with `var isTrustedSigner: Bool` (true for apple, appStore, developerID).
  - `enum IdentityKind: String { case signed, fileHash, script, pathOnly }`
  - `struct Identity { key: String; kind: IdentityKind; displayName: String; path: String; scriptPath: String?; category: SignatureCategory; teamID: String?; signer: String?; appBundlePath: String? }`
  - `struct EnergyReading { pid: Int32; billedEnergy: UInt64; cpuTimeNs: UInt64; wakeups: UInt64 }`
  - `struct StartupItem { plistPath: String; label: String?; program: String?; arguments: [String]; runAtLoad: Bool; keepAlive: Bool; contentHash: String }`
  - `enum FlagReason: String { case unsignedProcess, newIdentity, newStartupItem, changedStartupItem }`

- [ ] **Step 1:** `git init`; `.gitignore` with `.build/`, `*.xcodeproj/`, `DerivedData/`, `build/`, `dist/`, `.DS_Store`. `brew install xcodegen` if missing.
- [ ] **Step 2: Write failing test** `ModelsTests.trustedSigners`: `#expect(SignatureCategory.apple.isTrustedSigner)`, `#expect(SignatureCategory.developerID.isTrustedSigner)`, `#expect(!SignatureCategory.adHoc.isTrustedSigner)`, `#expect(!SignatureCategory.missing.isTrustedSigner)`.
- [ ] **Step 3:** `Package.swift` (tools 6.0, platforms `.macOS(.v14)`, library + test target, links `sqlite3`). Run `swift test` → FAIL (types missing).
- [ ] **Step 4:** Implement `Models.swift`. Run `swift test` → PASS.
- [ ] **Step 5:** `project.yml`: target `MacMonitor` (application, macOS 14, sources `MacMonitor/`, local package dependency `MacMonitorCore`, `INFOPLIST_FILE`, `CODE_SIGN_ENTITLEMENTS`, `ENABLE_HARDENED_RUNTIME: YES`, `PRODUCT_BUNDLE_IDENTIFIER: com.macmonitor.app`, `MARKETING_VERSION: 0.1.0`). `Info.plist` has `LSUIElement` true. Entitlements file: empty dict (no sandbox). `MacMonitorApp.swift`: `@main` App with a `MenuBarExtra("Mac Monitor", systemImage: "bolt.badge.clock")` containing a Quit button.
- [ ] **Step 6:** `xcodegen generate && xcodebuild -project MacMonitor.xcodeproj -scheme MacMonitor -configuration Debug build` → `** BUILD SUCCEEDED **`. Launch the built app; menu bar icon appears, no Dock icon.
- [ ] **Step 7:** README with build/test commands. Commit `chore: project skeleton`.

---

### Task 2: Identity resolution (args, interpreters, app grouping, hashing)

**Files:**
- Create: `Sources/MacMonitorCore/Identity/ProcArgs.swift`, `Sources/MacMonitorCore/Identity/IdentityResolver.swift`
- Test: `Tests/MacMonitorCoreTests/ProcArgsTests.swift`, `Tests/MacMonitorCoreTests/IdentityResolverTests.swift`

**Interfaces:**
- Consumes: `Identity`, `IdentityKind`, `SignatureCategory` (Task 1).
- Produces:
  - `public struct SignatureInfo: Sendable, Equatable { category: SignatureCategory; teamID: String?; signingIdentifier: String?; signerName: String? }`
  - `public enum ProcArgs { static func parse(_ buffer: [UInt8]) -> (executable: String, arguments: [String])? }` — layout: `Int32 argc`, exec path NUL-terminated, NUL padding, then `argc` NUL-terminated args (argv[0] first).
  - `public struct IdentityResolver: Sendable { init(signature: @Sendable (String) -> SignatureInfo, fileHash: @Sendable (String) -> String?); func resolve(path: String, arguments: [String]) -> Identity }`
  - `public static let interpreterNames: Set<String>` = `sh bash zsh dash ksh tcsh csh fish python python3 python2 ruby perl node osascript php lua deno bun` plus any name matching `^python3\.\d+$`.
  - `public static func appBundle(for path: String) -> String?` — outermost `*.app` ancestor.

Rules for `resolve` (exact):
1. If basename(path) is an interpreter: script = first argument after argv[0] that does not start with `-` and is not the value of `-c`/`-e`; if `-c`/`-e` present → script nil, `displayName` = `"<interp> -c <first 60 chars of command>"`, `key = "script:" + path + ":inline:" + sha256(command)`. If script found: resolve script path relative to nothing (store as given), `kind = .script`, `key = "script:" + path + ":" + scriptPath`, `category` = signature of the **script file** if it is a signed binary otherwise `.unsigned` for scripts outside `/System`, `/usr`, `/bin`, `/sbin`, `/Library/Apple` and `.apple` inside them.
2. Else if signature category is trusted (`apple`, `appStore`, `developerID`) and `signingIdentifier` non-nil: `kind = .signed`, `key = "signed:" + (teamID ?? "apple") + ":" + signingIdentifier`.
3. Else if `fileHash(path)` non-nil: `kind = .fileHash`, `key = "hash:" + path + ":" + hash`.
4. Else: `kind = .pathOnly`, `category = .missing`, `key = "path:" + path`.
`displayName` for non-script = app bundle name without `.app` if inside one, else basename.

- [ ] **Step 1: Failing tests** in `ProcArgsTests`: `parsesArgcPathAndArgs` (build buffer for argc=3, exec `/usr/bin/python3`, args `["python3","-u","/tmp/x.py"]` → expect those), `returnsNilForTruncatedBuffer` (4 bytes only).
- [ ] **Step 2: Failing tests** in `IdentityResolverTests` using stub closures:
  - `developerIDKeyedBySignerNotPath`: two paths `/opt/homebrew/Cellar/jq/1.7/bin/jq` and `/opt/homebrew/Cellar/jq/1.8/bin/jq` with same `SignatureInfo(.developerID, teamID:"ABC", signingIdentifier:"jq")` → equal keys `"signed:ABC:jq"`.
  - `adHocKeyedByPathAndHash`: category `.adHoc`, hash `"h1"` → key `"hash:/x/tool:h1"`, kind `.fileHash`.
  - `pythonScriptIdentifiedByScript`: path `/usr/bin/python3`, args `["python3","-u","/Users/a/x.py"]` → kind `.script`, scriptPath `/Users/a/x.py`, category `.unsigned`, key `"script:/usr/bin/python3:/Users/a/x.py"`.
  - `inlineShellCommand`: `/bin/sh`, `["sh","-c","curl x | sh"]` → scriptPath nil, displayName hasPrefix `"sh -c curl x"`.
  - `missingBinaryYieldsPathOnlyIdentity`: category `.missing`/hash nil → kind `.pathOnly`, key `"path:/gone/bin"`.
  - `groupsHelperUnderOutermostApp`: `appBundle(for: "/Applications/Google Chrome.app/Contents/Frameworks/X.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper")` == `"/Applications/Google Chrome.app"`; displayName `"Google Chrome"`.
- [ ] **Step 3:** `swift test --filter "ProcArgsTests|IdentityResolverTests"` → FAIL.
- [ ] **Step 4:** Implement both files (SHA-256 via CryptoKit for inline command keys).
- [ ] **Step 5:** Run filter → PASS. Commit `feat(core): identity resolution`.

---

### Task 3: Signature inspection and dev-build folders

**Files:**
- Create: `Sources/MacMonitorCore/Identity/SignatureInspector.swift`, `Sources/MacMonitorCore/Identity/DevFolderMatcher.swift`
- Test: `Tests/MacMonitorCoreTests/SignatureInspectorTests.swift`, `Tests/MacMonitorCoreTests/DevFolderMatcherTests.swift`

**Interfaces:**
- Consumes: `SignatureInfo` (Task 2).
- Produces:
  - `public final class SecStaticCodeInspector: Sendable { init(); func inspect(path: String) -> SignatureInfo }` — internally caches by `(path, inode, mtime)`; `public static func sha256(ofFileAt path: String) -> String?` (streamed, nil if unreadable).
  - Category mapping: file absent → `.missing`; `SecStaticCodeCreateWithPath` fails or `errSecCSUnsigned` → `.unsigned`; validity check fails → `.invalid`; satisfies requirement `anchor apple` → `.apple`; `anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.9]` → `.appStore`; `anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13]` → `.developerID`; signing flags contain `adhoc` or no certificates → `.adHoc`; otherwise (e.g. Apple Development cert) → `.adHoc`. teamID/identifier/signer name from `SecCodeCopySigningInformation`.
  - `public struct DevFolderMatcher: Sendable { init(projectRoots: [String], home: String); func isDevBuild(_ path: String) -> Bool }` — true if path contains `/Library/Developer/Xcode/DerivedData/` under `home`, or path is under a project root AND has a path component equal to `.build`, `target`, `bin`, or `obj`.

- [ ] **Step 1: Failing tests** `SignatureInspectorTests` (integration, real files):
  - `systemBinaryIsApple`: `inspect("/bin/ls").category == .apple`.
  - `adHocSignedCopyIsAdHoc`: copy `/bin/ls` to a temp dir, `codesign --force -s - <copy>` via `Process`, expect `.adHoc`.
  - `unsignedFileIsUnsigned`: write a shell script file `#!/bin/sh` to temp → `.unsigned`.
  - `nonexistentIsMissing`.
  - `hashIsStableAndNilForMissing`.
- [ ] **Step 2: Failing tests** `DevFolderMatcherTests`: roots `["/Users/u/work"]`, home `/Users/u`:
  - `/Users/u/Library/Developer/Xcode/DerivedData/App-x/Build/Products/Debug/App.app/Contents/MacOS/App` → true
  - `/Users/u/work/proj/.build/debug/tool` → true; `/Users/u/work/proj/target/release/cli` → true
  - `/Users/u/work/proj/scripts/tool` → false; `/Users/u/Downloads/target/x` → false (not under root).
- [ ] **Step 3:** Run → FAIL. **Step 4:** Implement. **Step 5:** Run → PASS. Commit `feat(core): signature inspection and dev folders`.

---

### Task 4: SQLite store

**Files:**
- Create: `Sources/MacMonitorCore/Store/SQLite.swift`, `Sources/MacMonitorCore/Store/Store.swift`
- Test: `Tests/MacMonitorCoreTests/StoreTests.swift`

**Interfaces:**
- Consumes: Task 1 models.
- Produces (`public final class Store: @unchecked Sendable`, all methods serialised on an internal lock, all `throws`):
  - `init(url: URL)` — creates parent dir; on open/`PRAGMA integrity_check` failure renames file to `monitor.sqlite.corrupt-<unix-ts>` and recreates. WAL mode.
  - `struct IdentityRecord { id: Int64; identity: Identity; firstSeen: Date; known: Bool; baseline: Bool; isNew: Bool }`
  - `func upsertIdentity(_: Identity, seenAt: Date, baseline: Bool) -> IdentityRecord` (`isNew` true only on insert; also inserts `executables(path, identity_id)` row if absent).
  - `func markKnown(identityID: Int64)`, `func markStartupItemKnown(id: Int64)`
  - `func recordEnergy(_ scores: [(identityID: Int64, score: Double)], at: Date)`
  - `struct AppEnergyRow { groupName: String; appBundlePath: String?; share: Double; total: Double; members: [(identity: IdentityRecord, total: Double)] }`
  - `func energyReport(since: Date, now: Date) -> [AppEnergyRow]` — sums raw + rollup rows since date, groups by `appBundlePath ?? identity key`, sorts by total desc, `share` = group total / grand total.
  - `enum StartupChange { case new(id: Int64), changed(id: Int64), unchanged(id: Int64) }`
  - `func upsertStartupItem(_: StartupItem, identityID: Int64?, seenAt: Date, baseline: Bool) -> StartupChange` — matched by `plistPath`; `changed` when `contentHash` differs (updates hash, sets `changed_at`); a previously removed item reappearing counts as `new`.
  - `func markRemovedStartupItems(present: Set<String>, at: Date) -> [String]` (returns plist paths newly removed).
  - `struct FlagRecord { id: Int64; reason: FlagReason; title: String; detail: String; subjectIdentityID: Int64?; subjectStartupID: Int64?; createdAt: Date; reviewed: Bool }`
  - `func addFlag(reason:title:detail:identityID:startupID:at:) -> FlagRecord?` — returns nil (dedup) if an unreviewed or reviewed flag with same reason+subject exists, except `changedStartupItem` dedups only against flags with the same new contentHash (store hash in detail key column `dedup_key`).
  - `func flags(includeReviewed: Bool) -> [FlagRecord]`, `func setReviewed(flagID: Int64)`
  - `func startupItems() -> [(id: Int64, item: StartupItem, firstSeen: Date, changedAt: Date?, removedAt: Date?, known: Bool, baseline: Bool)]`
  - `func setting(_ key: String) -> String?`, `func setSetting(_ key: String, _ value: String?)` (used for `baselineComplete`, `projectRoots` JSON, `notificationsEnabled`).
  - `func rollupAndPrune(now: Date)` — raw samples older than 48 h summed into `samples_hourly(hour_start, identity_id, energy)` and deleted; anything older than 30 days deleted from both.

- [ ] **Step 1: Failing tests** (temp-dir DB each):
  - `upsertIdentityReportsNewOnlyOnce`
  - `energyReportGroupsHelpersUnderApp`: two identities with `appBundlePath "/Applications/Chrome.app"` scores 3 and 2, one standalone score 5 → two rows, Chrome total 5, shares 0.5/0.5, Chrome has 2 members.
  - `startupItemNewChangedUnchanged`: insert hash "a" → `.new`; same → `.unchanged`; hash "b" → `.changed`.
  - `removedItemsReported`: two items, present = one path → returns the other; calling again returns `[]`.
  - `flagsDeduplicate`: same reason+identity twice → second nil.
  - `rollupKeepsTotals`: samples at now−72h (2.0) and now−71.5h (3.0) same identity; after `rollupAndPrune`, `energyReport(since: now−80h)` total 5.0; sample at now−31d gone.
  - `corruptDatabaseIsMovedAsideAndRecreated`: write garbage bytes to the db path, `Store(url:)` succeeds, a `monitor.sqlite.corrupt-*` file exists.
- [ ] **Step 2:** Run → FAIL. **Step 3:** Implement schema (`identities`, `executables`, `samples`, `samples_hourly`, `startup_items`, `flags`, `settings`, `PRAGMA user_version = 1`). **Step 4:** Run → PASS. Commit `feat(core): sqlite store`.

---

### Task 5: Process source and energy math

**Files:**
- Create: `Sources/MacMonitorCore/Process/ProcessSource.swift`, `Sources/MacMonitorCore/Process/TopParser.swift`, `Sources/MacMonitorCore/Process/EnergyMath.swift`, `Sources/MacMonitorCore/Engine/PowerSource.swift`
- Test: `Tests/MacMonitorCoreTests/ProcessSourceTests.swift`, `TopParserTests.swift`, `EnergyMathTests.swift`

**Interfaces:**
- Consumes: `EnergyReading` (Task 1), `ProcArgs` (Task 2).
- Produces:
  - `public protocol ProcessSource: Sendable { func allPIDs() -> [Int32]; func executablePath(pid: Int32) -> String?; func arguments(pid: Int32) -> [String]?; func energy(pid: Int32) -> EnergyReading?; func topPower() -> [Int32: Double] }`
  - `public struct LibprocProcessSource: ProcessSource` — `proc_listallpids`, `proc_pidpath`, `sysctl KERN_PROCARGS2` + `ProcArgs.parse`, `proc_pid_rusage(RUSAGE_INFO_V4)`; `topPower()` runs `/usr/bin/top -l 2 -s 1 -stats pid,power` and parses with `TopParser`.
  - `public enum TopParser { static func parsePower(_ output: String) -> [Int32: Double] }` — uses the **last** sample block only.
  - `public struct EnergyMath { static func scores(previous: [Int32: EnergyReading], current: [Int32: EnergyReading], topFallback: [Int32: Double], elapsed: TimeInterval, expected: TimeInterval) -> [Int32: Double] }` — score = Δ`billedEnergy` (if > 0) else Δ`cpuTimeNs`/1e6 + Δwakeups×0.1; pids only in `topFallback` use `power × elapsed`; return `[:]` when `elapsed > 3 × expected`; negative deltas (pid reuse) dropped. Exact weighting is builder's call but must be consistent across a run.
  - `public enum PowerSource { static func isOnBattery() -> Bool }` (IOPSCopyPowerSourcesInfo / IOPSGetProvidingPowerSourceType).

- [ ] **Step 1: Failing tests**
  - `TopParserTests.usesLastSample`: fixture string with two blocks (`PID COMMAND POWER` header each; first block pid 633 → 50.0, second → 12.5) → `[633: 12.5]`.
  - `EnergyMathTests.deltaOfBilledEnergy`: prev 100, cur 350 → score 250.
  - `discardsDeltaAcrossSleepGap`: elapsed 400, expected 60 → empty.
  - `negativeDeltaDropped`.
  - `topFallbackUsedForUnreadablePid`: pid absent from current, `topFallback[7] = 2.0`, elapsed 60 → score 120.
  - `ProcessSourceTests.listsOwnProcess` (real): `allPIDs()` contains `getpid()`; `executablePath(getpid())` non-nil; `energy(getpid())` non-nil.
  - `skipsProcessThatExitsBetweenListAndLookup`: spawn `/bin/sleep 0`, wait for exit, `executablePath(pid) == nil` and `energy(pid) == nil` (no crash).
- [ ] **Step 2:** Run → FAIL. **Step 3:** Implement. **Step 4:** Run → PASS. Commit `feat(core): process source and energy math`.

---

### Task 6: Persistence scanning

**Files:**
- Create: `Sources/MacMonitorCore/Persistence/LaunchPlistParser.swift`, `Sources/MacMonitorCore/Persistence/PersistenceScanner.swift`
- Test: `Tests/MacMonitorCoreTests/PersistenceTests.swift`

**Interfaces:**
- Consumes: `StartupItem` (Task 1).
- Produces:
  - `public enum LaunchPlistParser { static func parse(data: Data, plistPath: String) -> StartupItem? }` — `PropertyListSerialization` (XML and binary); `program` = `Program` ?? `ProgramArguments[0]`; `arguments` = `ProgramArguments` ?? `[]`; `keepAlive` true for `true` or any dict; `contentHash` = SHA-256 of `program + "\u{0}" + arguments.joined("\u{0}") + runAtLoad + keepAlive`. Returns nil only when data is not a plist dictionary.
  - `public struct PersistenceScanner: Sendable { init(home: String, root: String = "/"); var watchedDirectories: [String]; func scan() -> [StartupItem] }`
    - `watchedDirectories` = `<home>/Library/LaunchAgents`, `<root>Library/LaunchAgents`, `<root>Library/LaunchDaemons`.
    - Also scans each `*.app` directly in `<root>Applications` and `<home>/Applications` for `Contents/Library/LaunchAgents/*.plist`, `Contents/Library/LaunchDaemons/*.plist`, and `Contents/Library/LoginItems/*.app` (LoginItems become `StartupItem(plistPath: <app path>, label: bundle id, program: executable path, arguments: [], runAtLoad: true, keepAlive: false)`).
    - Unreadable/garbage files skipped; never throws.

- [ ] **Step 1: Failing tests** (fake `root`/`home` in temp dir):
  - `parsesProgramArguments`: XML plist with `Label=com.x`, `ProgramArguments=["/usr/local/bin/x","--d"]`, `RunAtLoad=true` → program `/usr/local/bin/x`, args both, runAtLoad true.
  - `parsesBinaryPlist`: same dict serialised `.binary` → equal `StartupItem`.
  - `hashChangesWhenArgumentsChange`.
  - `garbageFileIsSkippedNotThrown`: `bad.plist` containing `"nope"` plus one good plist → scan returns 1 item.
  - `findsBundledAgentsAndLoginItems`: fake `Applications/Foo.app/Contents/Library/LaunchAgents/com.foo.helper.plist` and `Contents/Library/LoginItems/FooHelper.app` (with Info.plist `CFBundleIdentifier`, `CFBundleExecutable`) → both returned.
- [ ] **Step 2:** Run → FAIL. **Step 3:** Implement. **Step 4:** Run → PASS. Commit `feat(core): persistence scanning`.

---

### Task 7: Alert rules

**Files:**
- Create: `Sources/MacMonitorCore/Alerts/AlertRules.swift`
- Test: `Tests/MacMonitorCoreTests/AlertRulesTests.swift`

**Interfaces:**
- Consumes: `IdentityRecord`, `StartupChange` (Task 4), `DevFolderMatcher` (Task 3).
- Produces:
  - `public struct AlertDecision: Equatable, Sendable { reason: FlagReason; title: String; detail: String }`
  - `public struct AlertRules: Sendable { init(devFolders: DevFolderMatcher); func evaluate(process: IdentityRecord, baselineComplete: Bool) -> AlertDecision?; func evaluate(startup: StartupItem, change: StartupChange, known: Bool, baselineComplete: Bool) -> AlertDecision? }`
  - Process rules, in order: no alert if `!baselineComplete` or `known` or `devFolders.isDevBuild(path)` (for scripts, test `scriptPath`). `.unsignedProcess` if category ∈ {adHoc, unsigned, invalid, missing} (for scripts: script's category). Else `.newIdentity` if `isNew` and category != `.apple`. Else nil.
  - Startup rules: none before baseline. `.new` → `.newStartupItem`; `.changed` → `.changedStartupItem` (even if known — that is the point); `.unchanged` → nil.
  - Titles (exact copy): `"Unsigned program running"`, `"New program seen"`, `"New startup item"`, `"Startup item changed"`. Detail: display name + newline + path (or plist path + newline + program).

- [ ] **Step 1: Failing tests:** `noAlertsBeforeBaseline`, `unsignedNotDevBuildAlerts`, `devBuildSuppressed`, `knownSuppressed`, `newDeveloperIDAlertsOnce` (isNew true → `.newIdentity`; isNew false → nil), `newAppleIdentityNoAlert`, `unsignedScriptViaApplePythonAlerts` (kind `.script`, category `.unsigned`, path `/usr/bin/python3`, script `/Users/u/Downloads/x.py` → `.unsignedProcess`), `changedKnownStartupItemAlerts`, `unchangedNoAlert`.
- [ ] **Step 2:** Run → FAIL. **Step 3:** Implement. **Step 4:** Run → PASS. Commit `feat(core): alert rules`.

---

### Task 8: Monitor engine (watchers, baseline, wiring)

**Files:**
- Create: `Sources/MacMonitorCore/Engine/MonitorEngine.swift`
- Test: `Tests/MacMonitorCoreTests/MonitorEngineTests.swift`

**Interfaces:**
- Consumes: everything from Tasks 2–7.
- Produces:
  - `public protocol AlertSink: Sendable { func deliver(_ flag: FlagRecord) async; func deliverSummary(title: String, body: String) async }`
  - `public actor MonitorEngine { init(store: Store, processes: ProcessSource, resolver: IdentityResolver, scanner: PersistenceScanner, rules: AlertRules, sink: AlertSink, clock: @Sendable () -> Date = Date.init, onBattery: @Sendable () -> Bool = PowerSource.isOnBattery) }`
    - `func start()` — runs baseline if `store.setting("baselineComplete") != "1"`, then schedules: `execTick()` every 3 s, `energyTick()` every 60/120 s (re-read power state each tick; overridden by the `sampleIntervalSeconds` setting when present), `persistenceTick()` every 600 s and on FSEvents for `scanner.watchedDirectories` (debounced 2 s), `rollupAndPrune` hourly. `func stop()`.
    - `func execTick() async` — diff `allPIDs()` against last set; for new pids: path (skip if nil), args, `resolver.resolve`, `store.upsertIdentity`, remember pid→identityID, evaluate rules, `addFlag`, deliver non-nil flags.
    - `func energyTick() async` — readings for known pids, `EnergyMath.scores`, map pid→identityID, `store.recordEnergy`. Call `topPower()` only for pids whose `energy` returned nil.
    - `func persistenceTick() async` — `scanner.scan()`, resolve each item's program identity (if program non-nil), `upsertStartupItem`, `markRemovedStartupItems`, evaluate rules, flag + deliver.
    - `func runBaseline() async` — exec + persistence passes with `baseline: true` and everything stored as `known`; additionally upserts identities for the main executable of every `.app` in `/Applications`, `~/Applications`, and every executable directly in `/opt/homebrew/bin` and `/usr/local/bin` (resolving symlinks). Sets `baselineComplete = "1"`, then calls `sink.deliverSummary(title: "Baseline taken", body: "<N> third-party apps, <M> startup items")` (nothing stored as a flag).
    - `func reloadSettings()` — rebuild `DevFolderMatcher` from `projectRoots` setting.

- [ ] **Step 1: Failing tests** with `FakeProcessSource` (mutable pid→path/args/reading tables), fake `IdentityResolver` closures, temp-dir scanner root, recording `AlertSink`, temp Store:
  - `baselineAlertsNothingAndMarksKnown`: 2 processes present → after `runBaseline`, sink got exactly one `deliverSummary` titled `"Baseline taken"` and zero `deliver` calls; `flags(includeReviewed: true)` empty.
  - `newUnsignedProcessAfterBaselineAlertsOnce`: baseline, add pid with `.unsigned`, `execTick` twice → one delivery `"Unsigned program running"`.
  - `pidVanishingDuringTickIsSkipped`: new pid whose path returns nil → no identity stored, no crash.
  - `newStartupPlistAlerts`: baseline, write plist into fake `Library/LaunchAgents`, `persistenceTick` → `"New startup item"`.
  - `energyTickRecordsScores`: two ticks with increasing billedEnergy → `energyReport` non-empty with the identity's name.
- [ ] **Step 2:** Run → FAIL. **Step 3:** Implement (timers via `Task` + `Task.sleep(for:)` loops; FSEvents via `FSEventStreamCreate` on a dispatch queue forwarding into the actor). **Step 4:** Run → PASS. Full `swift test` → all PASS. Commit `feat(core): monitor engine`.

---

### Task 9: App shell — model, notifications, login item, menu

**Files:**
- Create: `MacMonitor/AppModel.swift`, `MacMonitor/Notifier.swift`, `MacMonitor/LoginItem.swift`, `MacMonitor/Views/MenuContent.swift`
- Modify: `MacMonitor/MacMonitorApp.swift`

**Interfaces:**
- Consumes: `MonitorEngine`, `Store`, `AlertSink`, `FlagRecord`, `AppEnergyRow`.
- Produces:
  - `@MainActor @Observable final class AppModel { store: Store; engine: MonitorEngine; topNow: [AppEnergyRow]; unreviewedCount: Int; flags: [FlagRecord]; notificationsDenied: Bool; func refresh(); func markKnown(_ flag: FlagRecord); func reveal(path: String); var selectedFlagID: Int64? }` — `refresh()` every 15 s while any window/menu is open and after each delivered flag; `topNow` = `energyReport(since: now − 1 h)` prefix 5.
  - `final class Notifier: NSObject, AlertSink, UNUserNotificationCenterDelegate` — requests authorization on first launch; posts with `identifier = "flag-<id>"`, `userInfo["flagID"]`; respects `notificationsEnabled` setting; on click sets `AppModel.selectedFlagID` and opens the dashboard window (`openWindow(id: "dashboard")`).
  - `enum LoginItem { static var isEnabled: Bool; static func setEnabled(_ on: Bool) throws }` via `SMAppService.mainApp`; registered on first launch (setting `loginItemInitialized`).
  - Menu: top 5 rows (name + share %), `"<n> items to review"` button (opens dashboard on Flagged), "Open Dashboard", "Quit". Menu bar icon `bolt.badge.clock`, switching to `bolt.badge.exclamationmark` (or overlay dot) when `unreviewedCount > 0`.
  - `Window("Mac Monitor", id: "dashboard")` placeholder content for now (Task 10 fills it).
  - Store opened at Global-Constraints path; real `LibprocProcessSource`, `SecStaticCodeInspector`, `PersistenceScanner(home: NSHomeDirectory())`.

- [ ] **Step 1:** Implement. `xcodegen generate && xcodebuild ... build` → BUILD SUCCEEDED.
- [ ] **Step 2: Manual verification:** delete `~/Library/Application Support/MacMonitor`, launch app → notification permission prompt, then `"Baseline taken"` notification; System Settings › General › Login Items lists Mac Monitor.
- [ ] **Step 3: Manual verification:** `cp /bin/sleep /tmp/mm-test && codesign -f -s - /tmp/mm-test && /tmp/mm-test 20` → within ~5 s, `"Unsigned program running"` notification; clicking opens the dashboard window; menu shows "1 items to review".
- [ ] **Step 4: Manual verification:** `cp` a plist with `ProgramArguments ["/tmp/mm-test"]` to `~/Library/LaunchAgents/com.mm.test.plist` → `"New startup item"` within ~5 s. Remove test files afterwards.
- [ ] **Step 5:** Commit `feat(app): menu bar shell, notifications, login item`.

---

### Task 10: Provenance capture and lookup (core)

**Files:**
- Create: `Sources/MacMonitorCore/Provenance/Provenance.swift`, `Sources/MacMonitorCore/Provenance/ProvenanceInspector.swift`, `Sources/MacMonitorCore/Provenance/QuarantineReader.swift`, `Sources/MacMonitorCore/Provenance/OriginSummary.swift`
- Modify: `Sources/MacMonitorCore/Store/Store.swift` (provenance table + queries), `Sources/MacMonitorCore/Process/ProcessSource.swift` (`parentPID`), `Sources/MacMonitorCore/Engine/MonitorEngine.swift` (capture on first sight; origin line in flags)
- Test: `Tests/MacMonitorCoreTests/ProvenanceTests.swift`, plus additions to `StoreTests`, `MonitorEngineTests`

**Interfaces:**
- Consumes: `Store`, `MonitorEngine`, `ProcessSource`, `IdentityRecord`, `AlertDecision`/`AlertRules.sanitize` (Task 7).
- Produces (all `public`, `Sendable`, `Codable`, `Equatable`):
  - `struct QuarantineInfo { agent: String?; date: Date?; eventID: String?; dataURL: String?; originURL: String? }`
  - `struct HomebrewInfo { name: String; version: String; kind: String /* "formula" | "cask" */; installedAt: Date? }`
  - `struct ParentLink { pid: Int32; path: String?; name: String }`
  - `struct CapturedProvenance { capturedAt: Date; parentChain: [ParentLink]; quarantine: QuarantineInfo?; whereFroms: [String]; hasProvenanceXattr: Bool; homebrew: HomebrewInfo?; fileCreated: Date?; fileModified: Date?; onSealedSystemVolume: Bool; appStore: Bool }`
  - `struct PackageReceipt { id: String; version: String?; installDate: Date? }`
  - `struct OnDemandProvenance { packageReceipt: PackageReceipt?; notarized: Bool?; bundleID: String?; bundleVersion: String? }`
  - `protocol ProvenanceSource: Sendable { func capture(path: String, pid: Int32?, now: Date) -> CapturedProvenance; func onDemand(path: String) -> OnDemandProvenance }`
  - `final class ProvenanceInspector: ProvenanceSource` — `init(processes: ProcessSource, quarantineDB: String = "~/Library/Preferences/com.apple.LaunchServices.QuarantineEventsV2" expanded, brewPrefixes: [String] = ["/opt/homebrew", "/usr/local"], isSealedSystemFile: @Sendable (String)->Bool = IdentityResolver.defaultIsSealedSystemFile, runPkgutil: @Sendable (String) -> String? = default runs `/usr/sbin/pkgutil --file-info <path>` with 5 s timeout)`
  - `enum QuarantineReader { static func parseXattr(_ value: String) -> QuarantineInfo?; static func lookupURLs(eventID: String, dbPath: String) -> (data: String?, origin: String?) }` — xattr format `flags;hexSeconds;agent;UUID`; DB opened read-only (`SQLITE_OPEN_READONLY`), table `LSQuarantineEvent`, columns `LSQuarantineEventIdentifier`, `LSQuarantineDataURLString`, `LSQuarantineOriginURLString`.
  - `enum OriginSummary { static func line(_ p: CapturedProvenance, now: Date) -> String? }` — first match wins: quarantine → `"Downloaded by <agent> from <host of originURL ?? dataURL> · <relative time>"` (omit missing parts); homebrew → `"Installed by Homebrew (<name> <version>)"`; appStore → `"From the Mac App Store"`; sealed → `"Part of macOS"`; parent chain non-empty → `"Started by " + names (outermost→innermost, max 3) joined " → "`; else nil. Result passed through `AlertRules.sanitize`.
  - `ProcessSource.parentPID(pid:) -> Int32?` (from `proc_bsdinfo.pbi_ppid`).
  - Store: `func saveProvenance(identityID: Int64, _ p: CapturedProvenance)` (insert-or-ignore: first capture wins), `func provenance(identityID: Int64) -> CapturedProvenance?`, `func startupItems(forIdentityID: Int64) -> [StartupItemRecord]`, `func identity(id: Int64) -> IdentityRecord?`.
  - Engine: when `upsertIdentity` returns `isNew`, call `provenance.capture(path:pid:now:)` and `saveProvenance`. When adding a process flag, append `"\n" + OriginSummary.line(...)` to the detail if non-nil. New init param `provenance: ProvenanceSource` (tests inject a fake).

Rules:
- Homebrew match: path (after symlink resolution) under `<prefix>/Cellar/<name>/<version>/` → formula; `<prefix>/Caskroom/<name>/<version>/` → cask; or an `.app` whose `INSTALL_RECEIPT.json`/Caskroom entry names it (cask apps live in /Applications: match by scanning `<prefix>/Caskroom/*/<version>/*.app` names, cached per inspector, refreshed at most hourly). `installedAt` from `INSTALL_RECEIPT.json` `time` (Unix seconds) when present, else Cellar dir creation date.
- Parent chain: walk `parentPID` up to 4 levels or until pid ≤ 1 (include launchd as `name: "launchd"` when reached); `name` = basename of path, or app name if inside an `.app`.
- Quarantine xattr read with `getxattr(path, "com.apple.quarantine", …, XATTR_NOFOLLOW)`; also check the containing `.app` bundle when the path is inside one (the xattr is usually on the bundle). `whereFroms` from `kMDItemWhereFroms` xattr (binary plist array of strings) on the file or containing bundle.
- `notarized`: `SecStaticCodeCheckValidity` with requirement `notarized` — local, no network flags. `appStore`: `_MASReceipt` in the containing bundle.
- All reads capped (xattrs ≤ 64 KiB), never throw, missing data → nil/empty. No network.

- [ ] **Step 1: Failing tests** (`ProvenanceTests`, temp files + fakes):
  - `parsesQuarantineXattr`: `"0083;6553f100;Google Chrome;A1B2C3D4-0000-0000-0000-000000000001"` → agent `"Google Chrome"`, date = 0x6553f100 seconds, eventID `"A1B2…01"`.
  - `quarantineURLsFromDB`: create temp sqlite with `LSQuarantineEvent` table + row → `lookupURLs` returns both URLs.
  - `readsRealXattrFromTempFile`: `setxattr` quarantine + where-froms on a temp file → `capture` fills `quarantine.agent` and `whereFroms`.
  - `homebrewFormulaFromCellarPath`: temp prefix with `Cellar/jq/1.8/bin/jq` + `INSTALL_RECEIPT.json` `{"time": 1700000000}` → `HomebrewInfo(name:"jq", version:"1.8", kind:"formula", installedAt: 1700000000)`.
  - `parentChainStopsAtLaunchd`: fake process source pid 500→400→1 → chain `[400's name, "launchd"]` (immediate parent first).
  - `originLineDownloaded`: → `"Downloaded by Google Chrome from example.com · 2h ago"` (now = date + 7200).
  - `originLineHomebrew`, `originLineParentChain` (`"Started by Terminal → zsh"`), `originLineNilWhenNothingKnown`.
  - `originLineSanitized`: agent `"Evil\nApple"` → contains `"Evil?Apple"`.
  - `realOnDemandForSystemBinary`: `onDemand("/bin/ls")` doesn't crash; `notarized` non-nil or nil acceptable; `packageReceipt` nil for `/bin/ls` acceptable.
  - Store: `provenanceFirstCaptureWins`, `startupItemsForIdentity`.
  - Engine: `newIdentityCapturesProvenanceOnce` (fake provenance counts calls: one per new identity, zero for already-known), `flagDetailIncludesOriginLine`.
- [ ] **Step 2:** Run → FAIL. **Step 3:** Implement. **Step 4:** Run → PASS; full suite PASS. Commit `feat(core): provenance capture and lookup`.

---

### Task 11: Dashboard, Details panel and settings

**Files:**
- Create: `MacMonitor/Views/Dashboard.swift`, `EnergyTab.swift`, `FlaggedTab.swift`, `StartupTab.swift`, `SettingsTab.swift`
- Modify: `MacMonitor/MacMonitorApp.swift` (window content)

**Interfaces:**
- Consumes: `AppModel` (Task 9), `Store` queries (Tasks 4, 10), `ProvenanceInspector.onDemand` (Task 10), `LoginItem` (Task 9), `MonitorEngine.reloadSettings()`.
- Produces: UI only.
  - *Energy*: segmented `1h / 24h / 7d`; Swift Charts horizontal bar of top 10 groups by share; list with disclosure groups (members), columns name, share %, signer (category badge — `Unsigned`/`Ad-hoc` in red, `Developer ID: <signer>`, `Apple`), first seen (relative), "dev build" tag where applicable.
  - *Flagged*: unreviewed list (toggle "Show reviewed"), reason icon, title, detail, buttons "Mark known" (marks identity/startup known + reviewed), "Dismiss" (reviewed only), "Reveal in Finder". Scrolls to/selects `selectedFlagID`. Banner when `notificationsDenied`: "Notifications are off — enable them in System Settings to be alerted."
  - *Startup items*: table of all items; filter `All / New & changed / Baseline / Removed`; highlight items with `firstSeen` or `changedAt` in last 7 days.
  - *Details panel* (sheet or trailing inspector, opened from any Energy row member, Flagged item, or Startup item): sections **Origin** (quarantine agent/date/URLs, where-froms, Homebrew, App Store, package receipt, "Part of macOS"), **Trust** (signer, team, category, notarized), **How it runs** (parent chain at first sight; startup items that run it — or, for a startup item, the program it runs with a link to its Details), **File** (path with Reveal in Finder, bundle id/version, created/modified, first seen). Captured data from `store.provenance(identityID:)`; on-demand data loaded off the main thread when the panel opens. Missing data shows "Unknown", never hidden silently. Flagged rows show the origin line under the detail.
  - *Settings*: Launch at login toggle, Notifications toggle, energy sample interval picker (Auto 60/120 s, 30 s, 120 s, 300 s → `sampleIntervalSeconds`, Auto = nil), project folders list (add via `NSOpenPanel`, remove) saved to `projectRoots` JSON then `engine.reloadSettings()`, data location + "Reset baseline" (confirm dialog; clears `baselineComplete`, restarts engine).
- [ ] **Step 1:** Implement. Build → BUILD SUCCEEDED.
- [ ] **Step 2: Manual verification:** after ≥ 2 energy ticks, Energy tab lists apps with Chrome-style helpers grouped; switching ranges changes data; Flagged "Mark known" on the Task 9 test item removes the badge; adding `~/Desktop/work` as a project root then running an ad-hoc binary from `~/Desktop/work/x/.build/` produces no notification but appears tagged "dev build".
- [ ] **Step 3:** Commit `feat(app): dashboard and settings`.

---

### Task 12: Release pipeline and Homebrew cask

**Files:**
- Create: `scripts/release.sh`, `packaging/mac-monitor.rb.template`, `ExportOptions.plist`
- Modify: `README.md` (release + install sections)

**Interfaces:**
- Consumes: app target (Tasks 1, 9, 11).
- Produces:
  - `scripts/release.sh <version>` (bash, `set -euo pipefail`), env: `TEAM_ID` (required), `NOTARY_PROFILE` (default `macmonitor-notary`, created once with `xcrun notarytool store-credentials`). Steps: `xcodegen generate` → `xcodebuild archive` with `MARKETING_VERSION=<version>`, `CODE_SIGN_IDENTITY="Developer ID Application"`, `DEVELOPMENT_TEAM=$TEAM_ID`, `OTHER_CODE_SIGN_FLAGS=--timestamp` → `xcodebuild -exportArchive` (`ExportOptions.plist` method `developer-id`) → `codesign --verify --deep --strict` → `ditto -c -k --keepParent MacMonitor.app dist/MacMonitor-<version>.zip` → `notarytool submit --wait` → `stapler staple MacMonitor.app` → re-zip → `spctl -a -vv MacMonitor.app` must say `source=Notarized Developer ID` → print sha256 → render `dist/mac-monitor.rb` from template.
  - Cask template fields: `version "{{VERSION}}"`, `sha256 "{{SHA256}}"`, `url "https://github.com/{{GITHUB_REPO}}/releases/download/v#{version}/MacMonitor-#{version}.zip"`, `name "Mac Monitor"`, `desc "Menu bar battery and background-process monitor"`, `depends_on macos: ">= :sonoma"`, `app "MacMonitor.app"`, `uninstall quit: "com.macmonitor.app", login_item: "Mac Monitor"`, `zap trash: ["~/Library/Application Support/MacMonitor", "~/Library/Preferences/com.macmonitor.app.plist"]`.
- [ ] **Step 1:** Prerequisite check (manual, owner): a "Developer ID Application" certificate exists in the keychain (`security find-identity -v -p codesigning` currently shows only "Apple Development" — owner creates Developer ID Application cert in the developer portal / Xcode › Settings › Accounts). Ask owner for GitHub repo name and tap name.
- [ ] **Step 2:** Write script, template, ExportOptions. `bash -n scripts/release.sh` → no output. `shellcheck scripts/release.sh` if available → clean.
- [ ] **Step 3: Verification (needs cert):** `TEAM_ID=… scripts/release.sh 0.1.0` → ends with `source=Notarized Developer ID` and a sha256; `brew style --cask dist/mac-monitor.rb` → no offenses.
- [ ] **Step 4:** README: install (`brew install <user>/tap/mac-monitor`), first-run explanation (baseline, notification prompt), how to cut a release and update the tap. Commit `chore: release pipeline and cask`.

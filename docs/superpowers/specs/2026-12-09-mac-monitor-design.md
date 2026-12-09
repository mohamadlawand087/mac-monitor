# Mac Monitor — Design

Date: 2026-12-09
Status: Draft, awaiting approval

## Intent

A background Mac menu bar app that shows what is draining the battery and, more importantly,
flags software on the machine the owner doesn't recognise: unfamiliar processes and newly
installed or modified startup services. The owner wants awareness of their computer's behaviour
and to be **notified** promptly when something new or suspicious appears. It will be published
on Homebrew so others can install it.

## Goals

- Track energy use over time and show the top drainers (last hour / day / week), grouped by app.
- Identify each process: who signed it (Apple / named developer / unsigned), where it runs from,
  when it was first seen, and — for interpreters — which script it is running.
- Watch persistence locations and detect new and changed startup items.
- Notify immediately when something unrecognised appears (rules below).
- Let the owner mark items as "known" so they stop being flagged.
- Start automatically at login, run quietly from the menu bar.
- Distribute via Homebrew cask, Developer ID signed and notarized.

## Non-goals

- Not an antivirus: no malware signatures, no blocking or quarantining, and nothing is ever
  stopped automatically. (The one exception is the owner's own Quit / Force Quit click; see
  "Quitting from the dashboard".)
- No exact "mAh per app" figure — macOS doesn't expose one; we use the same kind of energy
  estimate Activity Monitor uses.
- No network monitoring, no cloud sync, no telemetry. All data stays local.
- No pre-login operation; it starts at login.
- No guaranteed capture of sub-second processes (would need root + EndpointSecurity entitlement).
- v1 does not watch cron/periodic, configuration profiles, system/kernel extensions, or shell rc
  files.
- No App Store build (needs to be unsandboxed). No in-app updater (Homebrew handles upgrades).

## Anti-goals

- The monitor must not itself be a noticeable battery drain.
- Must not bury the owner in alerts: no alert storms after upgrades, after first install, or on
  every local compile.
- Must not require admin/sudo.

## Constraints

- macOS 27, Apple silicon. Minimum supported macOS: 14 (SMAppService, Swift Charts, MenuBarExtra).
- Xcode at /Applications/Xcode.app; build with
  `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` (`xcode-select` points at CLT).
- Unsandboxed, hardened runtime, Developer ID Application signing, notarized + stapled
  (owner has a paid Apple Developer account).

## Approaches considered

1. **Native Swift menu bar app (chosen).** SwiftUI MenuBarExtra + dashboard window, login item
   via `SMAppService.mainApp`, `UserNotifications`, local SQLite. Lowest power, single app,
   code-signing APIs native. Cost: UI iteration slower than web.
2. Background script + localhost web dashboard. Fast UI iteration, but two pieces, script-level
   notifications, no menu bar presence. Rejected.
3. Electron/Tauri. Rejected: would itself be a top battery consumer.

Owner picked option 1.

## Design

### Identity model

An "executable identity" is what first-seen and "Mark known" key on:

- **Developer ID / App Store / Apple signed:** team ID + signing identifier. Upgrades and
  versioned paths (Homebrew Cellar, Chrome versioned helpers) keep the same identity, so no
  re-alerts.
- **Ad-hoc, linker-signed, unsigned, or invalid signature:** path + SHA-256 of the binary.
- **Interpreters** (sh, bash, zsh, python*, ruby, perl, node, osascript, …): identity is
  interpreter + script path (from `KERN_PROCARGS2` arguments); the script's location is what the
  alert rules evaluate. `-c` inline commands are shown with the command line.

"Mark known" stores the identity. The dashboard shows path and signer either way.

### Grouping

Executables are linked to their containing app bundle (outermost `.app`) when there is one.
Energy views rank apps, expandable to show individual helpers. Standalone binaries rank on their
own.

### Components

- **Exec watcher** — every 3 s, a cheap `proc_listallpids` diff. Only new pids are resolved
  (path, args, identity). This is what drives "immediate" alerts. Catches anything living ≥ a few
  seconds; sub-second processes may be missed (accepted, see non-goals). *(Builder's call on
  interval; owner can override.)*
- **Energy sampler** — every 60 s on AC, 120 s on battery: per-process energy delta. Preferred
  source `proc_pid_rusage` (`ri_billed_energy`, wakeups, CPU time); for processes it can't read
  without root, fall back to `top -l 2 -stats pid,power`. Normalised to share-% of the interval.
- **Identity resolver** — `SecStaticCode` signature check → {Apple, Developer ID (team name),
  App Store, ad-hoc/linker-signed, unsigned, invalid}; cached by path + inode + mtime.
- **Persistence watcher** — FSEvents + 10-minute periodic rescan of:
  - `~/Library/LaunchAgents`, `/Library/LaunchAgents`, `/Library/LaunchDaemons`
  - bundled SMAppService items: `Contents/Library/LaunchAgents|LaunchDaemons|LoginItems` inside
    apps in `/Applications` and `~/Applications`.
  Parses each plist → label, program + arguments, resolves the program's identity. Stores a
  content hash of (program, arguments, RunAtLoad/KeepAlive).
- **Store** — SQLite (system SQLite3 C API, no dependency) in
  `~/Library/Application Support/MacMonitor/`. Tables: `identities` (key, kind, signer, team,
  category, app_bundle, first_seen, known, baseline), `executables` (path, identity_id),
  `samples` (ts, identity_id, energy), `startup_items` (path, label, program, args_hash,
  identity_id, first_seen, changed_at, removed_at, known). Samples rolled up hourly after 48 h,
  pruned after 30 days.
- **Alerter** — notifies once per identity/item (deduplicated):
  - (a) running process with ad-hoc/unsigned/invalid signature, not known, **not under a
    developer build folder**;
  - (b) non-Apple identity seen for the first time after baseline;
  - (c) new startup item;
  - (d) known startup item whose program/arguments changed.
  Removed startup items are recorded and shown, not notified. Clicking a notification opens the
  dashboard on that item.
- **Developer build folders** — ad-hoc/unsigned binaries under these are logged and shown with a
  "dev build" tag but never notified: Xcode DerivedData, any `.build/`, `target/`, `bin/` and
  `obj/` inside a user-configured project root list (default: empty, onboarding suggests
  `~/Developer`, `~/Projects`, `~/Desktop/work` if they exist). Editable in Settings.
  *(Builder's default; owner can override.)*
- **Baseline** — on first launch, silently records: all running processes, all startup items,
  and the signers of every app in `/Applications`, `~/Applications`, and Homebrew prefixes
  (`/opt/homebrew`, `/usr/local`). Baseline identities are treated as **known** (no badge, no
  alerts) but remain reviewable under a "Baseline" filter in the Startup/Flagged tabs. One summary
  notification: "Baseline taken: N third-party apps, M startup items."
- **UI**
  - Menu bar icon with a dot when there are unreviewed flags; dropdown: top 5 apps by energy now,
    unreviewed count, "Open Dashboard", "Quit".
  - Dashboard window tabs:
    - *Energy* — ranked by app for 1h/24h/7d, share %, signer, first seen, bar chart (Swift
      Charts), expandable helpers.
    - *Flagged* — unreviewed items with reason, "Mark known" / "Reveal in Finder".
    - *Startup items* — all persistence entries; new/changed highlighted; baseline filter.
    - *Settings* — launch at login, notifications, sample interval, dev build folders.
  - App is `LSUIElement` (no Dock icon). Login item registered via `SMAppService.mainApp` on
    first launch (toggle in Settings).

### Provenance ("where did this come from?"), added 2026-12-09 at the owner's request

For any process identity or startup item, the dashboard shows a Details panel with everything that can be learned locally, with no network:

- **Origin:**
  - `com.apple.quarantine` xattr: the downloading agent, a timestamp, and an event UUID. The UUID is looked up in `~/Library/Preferences/com.apple.LaunchServices.QuarantineEventsV2` to get the data and origin URLs.
  - `kMDItemWhereFroms`, and whether `com.apple.provenance` is present.
  - Installer package receipt, from `pkgutil --file-info`, run on demand only.
  - Homebrew formula or cask, version and install time, from Cellar/Caskroom paths and `INSTALL_RECEIPT.json`. Never by running `brew`.
  - App Store, via `_MASReceipt`.
  - On the sealed system volume, which means it ships with macOS.
- **Trust:** signer and team, category, and notarized status (the `notarized` requirement, checked locally only).
- **How it runs:** the parent process chain at first sight, up to 4 ancestors. Also the startup items whose program is this identity, and, viewed from a startup item, the program it runs.
- **File facts:** path, bundle id and version, created and modified dates, first seen.

**Capture-time vs on-demand.** Clues that can vanish are captured once, when an identity is first seen, and stored as JSON: the parent chain, quarantine and where-froms, file dates, and the Homebrew match. Everything else (package receipt, notarization, bundle info) is computed when the panel opens.

**Notifications** gain a one-line origin summary, for example "Downloaded by Google Chrome from example.com · 2h ago", "Installed by Homebrew (jq 1.8)" or "Started by Terminal → zsh".

**Limits:** things copied in by scripts or other programs leave no origin trace beyond the parent and the file dates.

### Quitting from the dashboard (added 2026-12-09 at the owner's request)

The Energy table's right-click menu and the Details panel offer **Quit** and **Force Quit…**. Only the owner's click ever triggers them; nothing is stopped automatically.

- **Regular apps** (they have a Dock icon): Quit is the normal Cmd-Q request (`NSRunningApplication.terminate`), so the app can still ask about unsaved work. Force Quit (`forceTerminate`) asks for confirmation first.
- **Background programs running under the owner's account:** Quit sends SIGTERM to every running process of that identity. Force Quit sends SIGKILL, after a confirmation.
- **Not offered:**
  - macOS's own processes (Apple-signed with no regular app);
  - processes owned by another user or by root, which would need sudo, an anti-goal;
  - the monitor itself.
  The panel says which of these applies.
- **Keeps restarting:** a running identity that is the program of a startup item with `KeepAlive` gets a "Keeps restarting" badge in the Energy table and the Details panel. Quitting it warns that launchd will start it again and names the startup item. Removing that item is the real fix, and stays out of scope.

### Distribution

- Xcode project `MacMonitor.xcodeproj`, app target + unit test target for pure logic (identity
  derivation, signature categorisation, alert rules, dev-folder matching, plist parsing, rollups).
- `scripts/release.sh`: archive Release → sign with Developer ID Application (hardened runtime)
  → `notarytool submit --wait` → `stapler staple` → zip (`ditto -c -k --keepParent`) → print
  version + sha256.
- GitHub Releases host the zip.
- Own tap repo `homebrew-tap` with `Casks/mac-monitor.rb` (url, sha256, `depends_on macos`,
  `uninstall launchctl/quit`, `zap` Application Support + preferences). Official homebrew/cask
  submission later, once notability criteria are met.
- Credentials (Apple ID app-specific password / notarytool keychain profile, team ID) are never
  committed; release script reads a keychain profile.

## Left to the builder

- Exact energy metric derivation and normalisation.
- Icon artwork, visual styling.
- Behaviour across sleep (skip; resume on wake).
- Exact interpreter list.
- GitHub repo name / tap name (ask owner at release time).

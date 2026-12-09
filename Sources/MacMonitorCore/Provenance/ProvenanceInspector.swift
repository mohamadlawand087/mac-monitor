import Foundation
import Security

/// Reads provenance from local files only: xattrs, stat, Homebrew directories, the quarantine
/// database, and (on demand) `pkgutil` and the code signature. No network, never throws.
public final class ProvenanceInspector: ProvenanceSource, @unchecked Sendable {
    private let processes: any ProcessSource
    private let quarantineDB: String
    private let brewPrefixes: [String]
    private let isSealedSystemFile: @Sendable (String) -> Bool
    private let runPkgutil: @Sendable (String) -> String?

    private static let maxParents = 4
    private static let caskScanInterval: TimeInterval = 3600
    private static let maxReceiptSize = 1 << 20

    private let lock = NSLock()
    // Guarded by `lock`: casks by resolved app path and by app bundle name ("Foo.app"), and when scanned.
    private var caskApps = CaskApps()
    private var caskScannedAt: Date?

    public init(processes: any ProcessSource,
                quarantineDB: String = NSHomeDirectory() + "/Library/Preferences/com.apple.LaunchServices.QuarantineEventsV2",
                brewPrefixes: [String] = ["/opt/homebrew", "/usr/local"],
                isSealedSystemFile: @escaping @Sendable (String) -> Bool = IdentityResolver.defaultIsSealedSystemFile,
                runPkgutil: @escaping @Sendable (String) -> String? = ProvenanceInspector.defaultRunPkgutil) {
        self.processes = processes
        self.quarantineDB = quarantineDB
        self.brewPrefixes = brewPrefixes
        self.isSealedSystemFile = isSealedSystemFile
        self.runPkgutil = runPkgutil
    }

    // MARK: Capture

    public func capture(path: String, pid: Int32?, now: Date) -> CapturedProvenance {
        let resolved = Self.resolve(path)
        let bundle = IdentityResolver.appBundle(for: resolved)
        // The file first, then its containing bundle, where downloads usually carry their xattrs.
        let candidates = [resolved] + (bundle.map { [$0] } ?? [])

        var quarantine = candidates.lazy.compactMap { p -> QuarantineInfo? in
            guard let data = QuarantineReader.readXattr(path: p, name: "com.apple.quarantine") else { return nil }
            return QuarantineReader.parseXattr(String(decoding: data, as: UTF8.self))
        }.first
        if let id = quarantine?.eventID {
            let urls = QuarantineReader.lookupURLs(eventID: id, dbPath: quarantineDB)
            quarantine?.dataURL = urls.data
            quarantine?.originURL = urls.origin
        }
        let whereFroms = candidates.lazy.compactMap { QuarantineReader.whereFroms(path: $0) }.first ?? []
        let hasProvenance = candidates.contains { QuarantineReader.hasXattr(path: $0, name: "com.apple.provenance") }

        var st = stat()
        let statOK = stat(resolved, &st) == 0
        let appStore = bundle.map {
            FileManager.default.fileExists(atPath: $0 + "/Contents/_MASReceipt")
        } ?? false

        return CapturedProvenance(
            capturedAt: now,
            parentChain: pid.map(parentChain(of:)) ?? [],
            quarantine: quarantine,
            whereFroms: whereFroms,
            hasProvenanceXattr: hasProvenance,
            homebrew: homebrew(resolved: resolved, bundle: bundle, now: now),
            fileCreated: statOK ? Self.date(st.st_birthtimespec) : nil,
            fileModified: statOK ? Self.date(st.st_mtimespec) : nil,
            onSealedSystemVolume: statOK && isSealedSystemFile(resolved),
            appStore: appStore)
    }

    private static func resolve(_ path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        return URL(fileURLWithPath: (path as NSString).standardizingPath).resolvingSymlinksInPath().path
    }

    private static func date(_ ts: timespec) -> Date {
        Date(timeIntervalSince1970: TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1e9)
    }

    /// Ancestors of `pid`, immediate parent first: at most 4, ending at launchd (pid 1) when reached.
    private func parentChain(of pid: Int32) -> [ParentLink] {
        var chain: [ParentLink] = []
        var seen: Set<Int32> = [pid]
        var current = pid
        while chain.count < Self.maxParents, current > 1 {
            guard let parent = processes.parentPID(pid: current), parent >= 1, seen.insert(parent).inserted else { break }
            let path = processes.executablePath(pid: parent)
            let name: String
            if parent == 1 {
                name = "launchd"
            } else if let path {
                name = Self.displayName(path)
            } else {
                name = "pid \(parent)"
            }
            chain.append(ParentLink(pid: parent, path: path, name: name))
            current = parent
        }
        return chain
    }

    /// App name when inside an `.app`, else the file name.
    private static func displayName(_ path: String) -> String {
        if let bundle = IdentityResolver.appBundle(for: path) {
            var n = (bundle as NSString).lastPathComponent
            n.removeLast(4)
            if !n.isEmpty { return n }
        }
        return (path as NSString).lastPathComponent
    }

    // MARK: Homebrew

    private func homebrew(resolved: String, bundle: String?, now: Date) -> HomebrewInfo? {
        let fm = FileManager.default
        for prefix in brewPrefixes.map(Self.resolve) {
            for (dir, kind) in [("Cellar", "formula"), ("Caskroom", "cask")] {
                let root = prefix + "/" + dir + "/"
                guard resolved.hasPrefix(root) else { continue }
                let rest = resolved.dropFirst(root.count).split(separator: "/", omittingEmptySubsequences: true)
                guard rest.count >= 3 else { continue }  // <name>/<version>/<something>
                let name = String(rest[0]), version = String(rest[1])
                let versionDir = root + name + "/" + version
                let receipt = kind == "formula" ? versionDir + "/INSTALL_RECEIPT.json"
                                                : root + name + "/.metadata/INSTALL_RECEIPT.json"
                return HomebrewInfo(name: name, version: version, kind: kind,
                                    installedAt: Self.receiptTime(receipt) ?? Self.creationDate(versionDir, fm))
            }
        }
        guard let bundle else { return nil }
        return caskApp(bundle: bundle, now: now)
    }

    private struct CaskApps {
        var byPath: [String: HomebrewInfo] = [:]
        var byName: [String: HomebrewInfo] = [:]
    }

    /// The cask whose Caskroom entry points at `bundle`; or, for a bundle directly inside an
    /// `Applications` folder (where casks install), the cask that names an app of the same name.
    private func caskApp(bundle: String, now: Date) -> HomebrewInfo? {
        lock.lock()
        defer { lock.unlock() }
        if caskScannedAt.map({ abs(now.timeIntervalSince($0)) >= Self.caskScanInterval }) ?? true {
            caskApps = scanCaskApps()
            caskScannedAt = now
        }
        if let hit = caskApps.byPath[bundle] { return hit }
        let parent = (bundle as NSString).deletingLastPathComponent
        guard (parent as NSString).lastPathComponent == "Applications" else { return nil }
        return caskApps.byName[(bundle as NSString).lastPathComponent]
    }

    /// `<prefix>/Caskroom/<name>/<version>/*.app` entries, the highest version winning.
    private func scanCaskApps() -> CaskApps {
        let fm = FileManager.default
        var out = CaskApps()
        for prefix in brewPrefixes.map(Self.resolve) {
            let root = prefix + "/Caskroom"
            for name in ((try? fm.contentsOfDirectory(atPath: root)) ?? []).sorted() where !name.hasPrefix(".") {
                let caskDir = root + "/" + name
                let versions = ((try? fm.contentsOfDirectory(atPath: caskDir)) ?? [])
                    .filter { !$0.hasPrefix(".") && !$0.hasSuffix(".upgrading") }
                    .sorted { $0.compare($1, options: .numeric) == .orderedAscending }
                for version in versions {
                    let versionDir = caskDir + "/" + version
                    let apps = ((try? fm.contentsOfDirectory(atPath: versionDir)) ?? []).filter { $0.hasSuffix(".app") }
                    guard !apps.isEmpty else { continue }
                    let info = HomebrewInfo(name: name, version: version, kind: "cask",
                                            installedAt: Self.receiptTime(caskDir + "/.metadata/INSTALL_RECEIPT.json")
                                                ?? Self.creationDate(versionDir, fm))
                    for app in apps {
                        out.byName[app] = info
                        out.byPath[Self.resolve(versionDir + "/" + app)] = info
                    }
                }
            }
        }
        return out
    }

    /// `time` (Unix seconds) from an `INSTALL_RECEIPT.json`, read with a size cap.
    private static func receiptTime(_ path: String) -> Date? {
        guard let data = readCapped(path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let t = (obj["time"] as? NSNumber)?.doubleValue, t.isFinite, t > 0 else { return nil }
        return Date(timeIntervalSince1970: t)
    }

    /// File contents, or nil when unreadable or at least 1 MiB.
    private static func readCapped(_ path: String) -> Data? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        guard let data = try? h.read(upToCount: maxReceiptSize), data.count < maxReceiptSize else { return nil }
        return data
    }

    private static func creationDate(_ path: String, _ fm: FileManager) -> Date? {
        (try? fm.attributesOfItem(atPath: path))?[.creationDate] as? Date
    }

    // MARK: On demand

    public func onDemand(path: String) -> OnDemandProvenance {
        let resolved = Self.resolve(path)
        let bundle = IdentityResolver.appBundle(for: resolved)
        var bundleID: String?
        var bundleVersion: String?
        if let bundle,
           let data = Self.readCapped(bundle + "/Contents/Info.plist"),
           let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] {
            bundleID = plist["CFBundleIdentifier"] as? String
            bundleVersion = (plist["CFBundleShortVersionString"] as? String) ?? (plist["CFBundleVersion"] as? String)
        }
        return OnDemandProvenance(packageReceipt: runPkgutil(resolved).flatMap(Self.parsePkgutil),
                                  notarized: Self.notarized(bundle ?? resolved),
                                  bundleID: bundleID, bundleVersion: bundleVersion)
    }

    /// Checks the `notarized` requirement locally: no revocation or network flags.
    /// Unsigned or failing → false; Apple platform code (never notarized) or anything we cannot evaluate → nil.
    static func notarized(_ path: String) -> Bool? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var code: SecStaticCode?
        let created = SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code)
        if created == errSecCSUnsigned { return false }
        guard created == errSecSuccess, let code else { return nil }
        var req: SecRequirement?
        guard SecRequirementCreateWithString("notarized" as CFString, [], &req) == errSecSuccess, let req else { return nil }
        let status = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), req)
        switch status {
        case errSecSuccess: return true
        case errSecCSReqFailed:
            var apple: SecRequirement?
            if SecRequirementCreateWithString("anchor apple" as CFString, [], &apple) == errSecSuccess, let apple,
               SecStaticCodeCheckValidity(code, [], apple) == errSecSuccess { return nil }
            return false
        case errSecCSUnsigned: return false
        default: return nil
        }
    }

    /// First `pkgid:` block of `pkgutil --file-info` output.
    public static func parsePkgutil(_ output: String) -> PackageReceipt? {
        var id: String?
        var version: String?
        var installed: Date?
        for line in output.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "pkgid":
                if let id { return PackageReceipt(id: id, version: version, installDate: installed) }
                guard !value.isEmpty else { continue }
                id = value
            case "pkg-version" where id != nil && version == nil:
                version = value.isEmpty ? nil : value
            case "install-time" where id != nil && installed == nil:
                installed = Double(value).flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            default:
                continue
            }
        }
        return id.map { PackageReceipt(id: $0, version: version, installDate: installed) }
    }

    /// Runs `/usr/sbin/pkgutil --file-info <path>` with a 5 s timeout. Nil on any failure.
    @Sendable public static func defaultRunPkgutil(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/pkgutil")
        p.arguments = ["--file-info", path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }

        let timedOut = TimeoutFlag()
        let killer = DispatchWorkItem {
            timedOut.set()
            if p.isRunning { p.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: killer)
        // Read to EOF before waiting, so a full pipe buffer cannot deadlock pkgutil.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        guard !timedOut.value, p.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

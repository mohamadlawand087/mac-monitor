import Foundation

public struct PersistenceScanner: Sendable {
    public let home: String
    public let root: String
    private static let maxPlistBytes = 1 << 20

    public init(home: String, root: String = "/") {
        self.home = home.hasSuffix("/") && home.count > 1 ? String(home.dropLast()) : home
        self.root = root.hasSuffix("/") ? root : root + "/"
    }

    public var watchedDirectories: [String] {
        [home + "/Library/LaunchAgents", root + "Library/LaunchAgents", root + "Library/LaunchDaemons"]
    }

    public func scan() -> [StartupItem] {
        var items: [StartupItem] = []
        for dir in watchedDirectories { items += plists(in: dir) }
        for appsDir in [root + "Applications", home + "/Applications"] {
            for app in names(in: appsDir).filter({ $0.hasSuffix(".app") }) {
                let appPath = appsDir + "/" + app
                items += plists(in: appPath + "/Contents/Library/LaunchAgents")
                items += plists(in: appPath + "/Contents/Library/LaunchDaemons")
                let loginDir = appPath + "/Contents/Library/LoginItems"
                for login in names(in: loginDir).filter({ $0.hasSuffix(".app") }) {
                    if let item = loginItem(at: loginDir + "/" + login) { items.append(item) }
                }
            }
        }
        return items.sorted { $0.plistPath < $1.plistPath }
    }

    private func names(in dir: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted()
    }

    /// Every non-directory entry of a watched directory yields an item; nothing is silently dropped.
    private func plists(in dir: String) -> [StartupItem] {
        names(in: dir).compactMap { name in entry(at: dir + "/" + name) }
    }

    private func placeholder(_ path: String, program: String? = nil, hashInput: String) -> StartupItem {
        StartupItem(plistPath: path, label: nil, program: program, arguments: [],
                    runAtLoad: false, keepAlive: false,
                    contentHash: LaunchPlistParser.sha256Hex(Data(hashInput.utf8)))
    }

    private func unreadable(_ path: String, reason: String, attrs: [FileAttributeKey: Any]?) -> StartupItem {
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = Int64((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        return placeholder(path, hashInput: "unreadable:\(reason):\(size):\(mtime)")
    }

    private func entry(at path: String) -> StartupItem? {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: path) else {
            return unreadable(path, reason: "unreadable", attrs: nil)
        }
        let type = attrs[.type] as? FileAttributeType
        if type == .typeDirectory { return nil }
        if type == .typeSymbolicLink { return symlinkEntry(at: path) }
        guard type == .typeRegular else { return unreadable(path, reason: "unreadable", attrs: attrs) }
        switch readFile(path) {
        case .data(let d):
            return LaunchPlistParser.parse(data: d, plistPath: path)
                ?? unreadable(path, reason: "unparsable", attrs: attrs)
        case .oversized: return unreadable(path, reason: "oversized", attrs: attrs)
        case .failed: return unreadable(path, reason: "unreadable", attrs: attrs)
        }
    }

    private func symlinkEntry(at path: String) -> StartupItem {
        let fm = FileManager.default
        let raw = (try? fm.destinationOfSymbolicLink(atPath: path)) ?? ""
        let target = raw.hasPrefix("/") ? raw : ((path as NSString).deletingLastPathComponent + "/" + raw)
        let resolved = URL(fileURLWithPath: target).resolvingSymlinksInPath().path
        let fail = placeholder(path, program: resolved, hashInput: "symlink-unreadable:" + resolved)
        guard let attrs = try? fm.attributesOfItem(atPath: resolved),
              attrs[.type] as? FileAttributeType == .typeRegular,
              case .data(let d) = readFile(resolved),
              var item = LaunchPlistParser.parse(data: d, plistPath: path) else { return fail }
        var input = Data(("symlink:" + resolved + "\u{0}").utf8)
        input.append(d)
        item.contentHash = LaunchPlistParser.sha256Hex(input)
        return item
    }

    private func loginItem(at appPath: String) -> StartupItem? {
        guard case .data(let data) = readFile(appPath + "/Contents/Info.plist"),
              let dict = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
              let id = dict["CFBundleIdentifier"] as? String,
              let exe = dict["CFBundleExecutable"] as? String else { return nil }
        let program = appPath + "/Contents/MacOS/" + exe
        var material = data
        material.append(Data(("\u{0}" + program).utf8))
        let hash = LaunchPlistParser.sha256Hex(material)
        return StartupItem(plistPath: appPath, label: id, program: program, arguments: [],
                           runAtLoad: true, keepAlive: false, contentHash: hash)
    }

    private enum ReadResult { case data(Data), oversized, failed }

    /// Reads a file of at most 1 MiB (follows symlinks; callers decide when that is allowed).
    private func readFile(_ path: String) -> ReadResult {
        let url = URL(fileURLWithPath: path)
        guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              v.isRegularFile == true else { return .failed }
        if (v.fileSize ?? 0) > Self.maxPlistBytes { return .oversized }
        guard let data = try? Data(contentsOf: url) else { return .failed }
        return data.count > Self.maxPlistBytes ? .oversized : .data(data)
    }
}

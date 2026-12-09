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

    private func plists(in dir: String) -> [StartupItem] {
        names(in: dir).filter { $0.hasSuffix(".plist") }.compactMap { name in
            let path = dir + "/" + name
            guard let data = readRegularFile(path) else { return nil }
            return LaunchPlistParser.parse(data: data, plistPath: path)
        }
    }

    private func loginItem(at appPath: String) -> StartupItem? {
        guard let data = readRegularFile(appPath + "/Contents/Info.plist"),
              let dict = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
              let id = dict["CFBundleIdentifier"] as? String,
              let exe = dict["CFBundleExecutable"] as? String else { return nil }
        let program = appPath + "/Contents/MacOS/" + exe
        let material = Data((program + "\u{0}" + id).utf8)
        let hash = LaunchPlistParser.sha256Hex(material)
        return StartupItem(plistPath: appPath, label: id, program: program, arguments: [],
                           runAtLoad: true, keepAlive: false, contentHash: hash)
    }

    /// Reads only regular, non-symlink files of at most 1 MiB.
    private func readRegularFile(_ path: String) -> Data? {
        let url = URL(fileURLWithPath: path)
        guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              v.isSymbolicLink != true, v.isRegularFile == true,
              (v.fileSize ?? 0) <= Self.maxPlistBytes,
              let data = try? Data(contentsOf: url), data.count <= Self.maxPlistBytes else { return nil }
        return data
    }
}

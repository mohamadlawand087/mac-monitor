import Foundation

/// The `projectRoots` setting: folders whose build output is tagged "dev build" and never notified.
public enum ProjectRoots {
    /// Folders offered in Settings, and seeded on first launch when they exist.
    public static let suggested = ["~/Developer", "~/Projects", "~/Desktop/work"]

    /// Expands a leading "~" against `home` (not the process's home, so tests can use a fake one).
    public static func expand(_ path: String, home: String) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home + String(path.dropFirst(1)) }
        return path
    }

    /// The suggested folders that exist as directories under `home`, expanded.
    public static func existingSuggestions(home: String) -> [String] {
        suggested.map { expand($0, home: home) }.filter { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    /// First launch only: when `projectRoots` has never been set, saves the suggested folders that
    /// exist (possibly none, saved as "[]"). A value already saved, even "[]", is never touched.
    /// Returns true when it wrote the setting.
    @discardableResult
    public static func seedIfUnset(store: Store, home: String) throws -> Bool {
        guard try store.setting("projectRoots") == nil else { return false }
        let enc = JSONEncoder()
        enc.outputFormatting = .withoutEscapingSlashes
        let data = try enc.encode(existingSuggestions(home: home))
        try store.setSetting("projectRoots", String(decoding: data, as: UTF8.self))
        return true
    }
}

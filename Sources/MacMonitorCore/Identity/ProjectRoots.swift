import Foundation

/// The `projectRoots` setting: folders whose build output is tagged "dev build" and never notified.
public enum ProjectRoots {
    /// Folders offered in onboarding and Settings when they exist.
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

    /// Onboarding: while `projectRoots` has never been set, the suggested folders that exist (possibly
    /// none); nil once it has been set, even to "[]". Writes nothing: the owner chooses whether to add
    /// them, because a project folder mutes alerts for unsigned builds inside it.
    public static func onboardingSuggestions(store: Store, home: String) throws -> [String]? {
        guard try store.setting("projectRoots") == nil else { return nil }
        return existingSuggestions(home: home)
    }

    /// The setting's JSON form.
    public static func encode(_ roots: [String]) throws -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = .withoutEscapingSlashes
        return String(decoding: try enc.encode(roots), as: UTF8.self)
    }
}

import Foundation

public struct DevFolderMatcher: Sendable {
    private let projectRoots: [String]
    private let derivedData: String

    private static let buildDirNames: Set<String> = [".build", "target", "bin", "obj"]

    public init(projectRoots: [String], home: String) {
        self.projectRoots = projectRoots.map { Self.canonical($0) }
        self.derivedData = Self.canonical(home) + "/library/developer/xcode/deriveddata/"
    }

    public func isDevBuild(_ rawPath: String) -> Bool {
        guard rawPath.hasPrefix("/") else { return false }
        let path = Self.canonical(rawPath)
        guard path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return false }
        if path.hasPrefix(derivedData) { return true }
        guard projectRoots.contains(where: { path.hasPrefix($0 + "/") }) else { return false }
        return path.split(separator: "/").dropLast()
            .contains { Self.buildDirNames.contains(String($0)) }
    }

    /// Standardized, symlink-resolved, trailing-slash-free and lowercased (APFS is case-insensitive).
    private static func canonical(_ p: String) -> String {
        var s = ((p as NSString).standardizingPath as NSString).resolvingSymlinksInPath
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s.lowercased()
    }
}

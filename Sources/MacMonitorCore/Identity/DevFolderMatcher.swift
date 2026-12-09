import Foundation

public struct DevFolderMatcher: Sendable {
    private let projectRoots: [String]
    private let derivedData: String

    private static let buildDirNames: Set<String> = [".build", "target", "bin", "obj"]

    public init(projectRoots: [String], home: String) {
        self.projectRoots = projectRoots.map { Self.normalized($0) }
        self.derivedData = Self.normalized(home) + "/Library/Developer/Xcode/DerivedData/"
    }

    public func isDevBuild(_ path: String) -> Bool {
        if path.hasPrefix(derivedData) { return true }
        guard projectRoots.contains(where: { path.hasPrefix($0 + "/") }) else { return false }
        return path.split(separator: "/").dropLast()
            .contains { Self.buildDirNames.contains(String($0)) }
    }

    private static func normalized(_ p: String) -> String {
        var s = p
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }
}

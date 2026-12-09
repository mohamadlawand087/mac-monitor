import Testing
import Foundation
@testable import MacMonitorCore

@Suite struct ProjectRootsTests {
    private func makeStore() throws -> (Store, String) {
        let dir = NSTemporaryDirectory() + "roots-" + UUID().uuidString
        let home = dir + "/home"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        return (try Store(url: URL(fileURLWithPath: dir + "/db/monitor.sqlite")), home)
    }

    private func roots(_ store: Store) throws -> [String]? {
        try store.setting("projectRoots").map { try JSONDecoder().decode([String].self, from: Data($0.utf8)) }
    }

    @Test func seedsExistingSuggestionsWhenNeverSet() throws {
        let (store, home) = try makeStore()
        try FileManager.default.createDirectory(atPath: home + "/Developer", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: home + "/Desktop/work", withIntermediateDirectories: true)
        #expect(try ProjectRoots.seedIfUnset(store: store, home: home))
        #expect(try roots(store) == [home + "/Developer", home + "/Desktop/work"])
    }

    @Test func seedsEmptyListWhenNoSuggestionExists() throws {
        let (store, home) = try makeStore()
        #expect(try ProjectRoots.seedIfUnset(store: store, home: home))
        #expect(try roots(store) == [])
        // A second launch finds the setting and leaves it alone, even after a folder appears.
        try FileManager.default.createDirectory(atPath: home + "/Projects", withIntermediateDirectories: true)
        #expect(try !ProjectRoots.seedIfUnset(store: store, home: home))
        #expect(try roots(store) == [])
    }

    @Test func neverOverwritesExplicitValue() throws {
        let (store, home) = try makeStore()
        try FileManager.default.createDirectory(atPath: home + "/Developer", withIntermediateDirectories: true)
        try store.setSetting("projectRoots", "[\"/elsewhere\"]")
        #expect(try !ProjectRoots.seedIfUnset(store: store, home: home))
        #expect(try roots(store) == ["/elsewhere"])
    }

    @Test func suggestionsAreTildePaths() {
        #expect(ProjectRoots.suggested.allSatisfy { $0.hasPrefix("~/") })
        #expect(ProjectRoots.expand("~/Developer", home: "/Users/x") == "/Users/x/Developer")
    }
}

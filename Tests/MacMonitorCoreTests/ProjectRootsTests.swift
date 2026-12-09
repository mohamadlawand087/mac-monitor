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

    @Test func suggestsExistingFoldersWhileUnsetAndWritesNothing() throws {
        let (store, home) = try makeStore()
        try FileManager.default.createDirectory(atPath: home + "/Developer", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: home + "/Desktop/work", withIntermediateDirectories: true)
        #expect(try ProjectRoots.onboardingSuggestions(store: store, home: home)
                == [home + "/Developer", home + "/Desktop/work"])
        #expect(try store.setting("projectRoots") == nil)
    }

    @Test func noSuggestionsWhenNoFolderExists() throws {
        let (store, home) = try makeStore()
        #expect(try ProjectRoots.onboardingSuggestions(store: store, home: home) == [])
        #expect(try store.setting("projectRoots") == nil)
    }

    @Test func noSuggestionsOnceSetEvenToEmpty() throws {
        let (store, home) = try makeStore()
        try FileManager.default.createDirectory(atPath: home + "/Developer", withIntermediateDirectories: true)
        try store.setSetting("projectRoots", "[]")
        #expect(try ProjectRoots.onboardingSuggestions(store: store, home: home) == nil)
        try store.setSetting("projectRoots", "[\"/elsewhere\"]")
        #expect(try ProjectRoots.onboardingSuggestions(store: store, home: home) == nil)
        #expect(try store.setting("projectRoots") == "[\"/elsewhere\"]")
    }

    @Test func encodeRoundTrips() throws {
        let json = try ProjectRoots.encode(["/Users/x/Developer"])
        #expect(json == "[\"/Users/x/Developer\"]")
        #expect(try JSONDecoder().decode([String].self, from: Data(json.utf8)) == ["/Users/x/Developer"])
    }

    @Test func suggestionsAreTildePaths() {
        #expect(ProjectRoots.suggested.allSatisfy { $0.hasPrefix("~/") })
        #expect(ProjectRoots.expand("~/Developer", home: "/Users/x") == "/Users/x/Developer")
    }
}

import Testing
import Foundation
@testable import MacMonitorCore

private func makeTemp() throws -> String {
    let d = NSTemporaryDirectory() + "pers-" + UUID().uuidString
    try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
    return d
}

private func makeSample() -> [String: Any] { [
    "Label": "com.x",
    "ProgramArguments": ["/usr/local/bin/x", "--d"],
    "RunAtLoad": true,
] }

private func write(_ dict: [String: Any], format: PropertyListSerialization.PropertyListFormat = .xml, to path: String) throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    let data = try PropertyListSerialization.data(fromPropertyList: dict, format: format, options: 0)
    try data.write(to: URL(fileURLWithPath: path))
}

@Suite struct PersistenceTests {
    @Test func parsesProgramArguments() throws {
        let data = try PropertyListSerialization.data(fromPropertyList: makeSample(), format: .xml, options: 0)
        let item = try #require(LaunchPlistParser.parse(data: data, plistPath: "/p.plist"))
        #expect(item.label == "com.x")
        #expect(item.program == "/usr/local/bin/x")
        #expect(item.arguments == ["/usr/local/bin/x", "--d"])
        #expect(item.runAtLoad)
        #expect(!item.keepAlive)
    }

    @Test func parsesBinaryPlist() throws {
        let x = try PropertyListSerialization.data(fromPropertyList: makeSample(), format: .xml, options: 0)
        let b = try PropertyListSerialization.data(fromPropertyList: makeSample(), format: .binary, options: 0)
        #expect(LaunchPlistParser.parse(data: x, plistPath: "/p") == LaunchPlistParser.parse(data: b, plistPath: "/p"))
    }

    @Test func programKeyAndKeepAliveDict() throws {
        let d: [String: Any] = ["Program": "/bin/y", "KeepAlive": ["SuccessfulExit": false]]
        let data = try PropertyListSerialization.data(fromPropertyList: d, format: .xml, options: 0)
        let item = try #require(LaunchPlistParser.parse(data: data, plistPath: "/p"))
        #expect(item.program == "/bin/y")
        #expect(item.arguments == [])
        #expect(item.keepAlive)
        #expect(!item.runAtLoad)
        #expect(item.contentHash.count == 64)
    }

    @Test func hashChangesWhenArgumentsChange() throws {
        var d2 = makeSample()
        d2["ProgramArguments"] = ["/usr/local/bin/x", "--e"]
        let a = try PropertyListSerialization.data(fromPropertyList: makeSample(), format: .xml, options: 0)
        let b = try PropertyListSerialization.data(fromPropertyList: d2, format: .xml, options: 0)
        #expect(LaunchPlistParser.parse(data: a, plistPath: "/p")?.contentHash != LaunchPlistParser.parse(data: b, plistPath: "/p")?.contentHash)
    }

    @Test func nonDictionaryIsNil() {
        #expect(LaunchPlistParser.parse(data: Data("nope".utf8), plistPath: "/p") == nil)
    }

    @Test func garbageFileIsSkippedNotThrown() throws {
        let root = try makeTemp() + "/"
        let home = try makeTemp()
        defer { try? FileManager.default.removeItem(atPath: root); try? FileManager.default.removeItem(atPath: home) }
        let dir = home + "/Library/LaunchAgents"
        try write(makeSample(), to: dir + "/good.plist")
        try "nope".write(toFile: dir + "/bad.plist", atomically: true, encoding: .utf8)
        let items = PersistenceScanner(home: home, root: root).scan()
        #expect(items.count == 1)
        #expect(items[0].label == "com.x")
    }

    @Test func findsBundledAgentsAndLoginItems() throws {
        let root = try makeTemp() + "/"
        let home = try makeTemp()
        defer { try? FileManager.default.removeItem(atPath: root); try? FileManager.default.removeItem(atPath: home) }
        let app = root + "Applications/Foo.app"
        try write(["Label": "com.foo.helper", "Program": "/x"], to: app + "/Contents/Library/LaunchAgents/com.foo.helper.plist")
        let login = app + "/Contents/Library/LoginItems/FooHelper.app"
        try write(["CFBundleIdentifier": "com.foo.login", "CFBundleExecutable": "FooHelper"], to: login + "/Contents/Info.plist")
        // LoginItems app missing keys is skipped
        try write(["CFBundleIdentifier": "com.foo.broken"], to: app + "/Contents/Library/LoginItems/Broken.app/Contents/Info.plist")
        let items = PersistenceScanner(home: home, root: root).scan()
        #expect(items.count == 2)
        let li = try #require(items.first { $0.plistPath == login })
        #expect(li.label == "com.foo.login")
        #expect(li.program == login + "/Contents/MacOS/FooHelper")
        #expect(li.runAtLoad && !li.keepAlive && li.arguments.isEmpty)
        #expect(items.contains { $0.label == "com.foo.helper" })
        #expect(items.map(\.plistPath) == items.map(\.plistPath).sorted())
    }

    @Test func skipsSymlinksAndOversized() throws {
        let root = try makeTemp() + "/"
        let home = try makeTemp()
        let outside = try makeTemp()
        defer { for p in [root, home, outside] { try? FileManager.default.removeItem(atPath: p) } }
        let dir = root + "Library/LaunchDaemons"
        try write(makeSample(), to: outside + "/real.plist")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: dir + "/link.plist", withDestinationPath: outside + "/real.plist")
        var big = makeSample()
        big["Pad"] = String(repeating: "a", count: 1_100_000)
        try write(big, to: dir + "/big.plist")
        #expect(PersistenceScanner(home: home, root: root).scan().isEmpty)
    }

    @Test func watchedDirectories() {
        let s = PersistenceScanner(home: "/Users/u", root: "/")
        #expect(s.watchedDirectories == ["/Users/u/Library/LaunchAgents", "/Library/LaunchAgents", "/Library/LaunchDaemons"])
    }
}

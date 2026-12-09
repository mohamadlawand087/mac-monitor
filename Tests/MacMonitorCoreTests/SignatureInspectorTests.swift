import Testing
import Foundation
@testable import MacMonitorCore

@Suite struct SignatureInspectorTests {
    private func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory
            .appendingPathComponent("sigtest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    @Test func systemBinaryIsApple() {
        let info = SecStaticCodeInspector().inspect(path: "/bin/ls")
        #expect(info.category == .apple)
        #expect(info.signingIdentifier != nil)
    }

    @Test func adHocSignedCopyIsAdHoc() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let copy = dir.appendingPathComponent("ls-copy").path
        try FileManager.default.copyItem(atPath: "/bin/ls", toPath: copy)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        p.arguments = ["--force", "-s", "-", copy]
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        #expect(p.terminationStatus == 0)
        #expect(SecStaticCodeInspector().inspect(path: copy).category == .adHoc)
    }

    @Test func unsignedFileIsUnsigned() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("script.sh")
        try "#!/bin/sh\necho hi\n".write(to: f, atomically: true, encoding: .utf8)
        #expect(SecStaticCodeInspector().inspect(path: f.path).category == .unsigned)
    }

    @Test func nonexistentIsMissing() {
        #expect(SecStaticCodeInspector().inspect(path: "/nonexistent/\(UUID().uuidString)").category == .missing)
    }

    @Test func hashIsStableAndNilForMissing() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("a.txt")
        try "abc".write(to: f, atomically: true, encoding: .utf8)
        let h = SecStaticCodeInspector.sha256(ofFileAt: f.path)
        #expect(h == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(h == SecStaticCodeInspector.sha256(ofFileAt: f.path))
        #expect(SecStaticCodeInspector.sha256(ofFileAt: "/nonexistent/x") == nil)
    }

    private func adHocCopy(in dir: URL) throws -> String {
        let copy = dir.appendingPathComponent("ls-copy").path
        try FileManager.default.copyItem(atPath: "/bin/ls", toPath: copy)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        p.arguments = ["--force", "-s", "-", copy]
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        #expect(p.terminationStatus == 0)
        return copy
    }

    @Test func tamperedAdHocIsInvalid() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let copy = try adHocCopy(in: dir)
        // Flip a byte in the middle of the file (inside a signed page, within __TEXT).
        var data = try Data(contentsOf: URL(fileURLWithPath: copy))
        data[data.count / 2] ^= 0xFF
        try data.write(to: URL(fileURLWithPath: copy))
        #expect(SecStaticCodeInspector().inspect(path: copy).category == .invalid)
    }

    @Test func cacheInvalidatesOnRewrite() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let copy = try adHocCopy(in: dir)
        let inspector = SecStaticCodeInspector()
        #expect(inspector.inspect(path: copy).category == .adHoc)
        try FileManager.default.removeItem(atPath: copy)
        try "#!/bin/sh\necho hi\n".write(toFile: copy, atomically: true, encoding: .utf8)
        #expect(inspector.inspect(path: copy).category == .unsigned)
    }

    private func firstApp(named names: [String], expecting cat: SignatureCategory) -> (String, SignatureInfo)? {
        let inspector = SecStaticCodeInspector()
        for n in names {
            let app = "/Applications/\(n).app"
            guard let exe = Bundle(path: app)?.executablePath else { continue }
            let info = inspector.inspect(path: exe)
            if info.category == cat { return (app, info) }
        }
        return nil
    }

    @Test func realDeveloperIDAppIfPresent() {
        let names = ["Google Chrome", "Slack", "Visual Studio Code", "iTerm", "Firefox", "Docker", "zoom.us", "Zoom", "Canva"]
        guard let (app, info) = firstApp(named: names, expecting: .developerID) else {
            print("SKIP realDeveloperIDAppIfPresent: no Developer ID app found")
            return
        }
        print("realDeveloperIDAppIfPresent used \(app)")
        #expect(info.category == .developerID)
        #expect(info.teamID != nil)
    }

    @Test func realAppStoreAppIfPresent() {
        let apps = ((try? FileManager.default.contentsOfDirectory(atPath: "/Applications")) ?? [])
            .filter { $0.hasSuffix(".app") }
            .filter { FileManager.default.fileExists(atPath: "/Applications/\($0)/Contents/_MASReceipt") }
            .map { String($0.dropLast(4)) }
        guard let (app, info) = firstApp(named: apps, expecting: .appStore) else {
            print("SKIP realAppStoreAppIfPresent: no App Store app found")
            return
        }
        print("realAppStoreAppIfPresent used \(app)")
        #expect(info.category == .appStore)
    }
}

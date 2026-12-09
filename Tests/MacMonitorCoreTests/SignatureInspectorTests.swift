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

    private func mainExecutable(_ app: String) -> String? { Bundle(path: app)?.executablePath }

    private func codesignAuthorities(_ app: String) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        p.arguments = ["-dvv", app]
        let pipe = Pipe()
        p.standardError = pipe
        p.standardOutput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private var installedApps: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: "/Applications")) ?? [])
            .filter { $0.hasSuffix(".app") }.sorted().map { "/Applications/\($0)" }
    }

    @Test func realDeveloperIDAppIfPresent() {
        // Candidate chosen by codesign output, independent of the inspector under test.
        let candidate = installedApps.first { app in
            mainExecutable(app) != nil
                && codesignAuthorities(app).split(separator: "\n")
                    .contains { $0.hasPrefix("Authority=Developer ID Application:") }
        }
        guard let app = candidate, let exe = mainExecutable(app) else {
            print("SKIP realDeveloperIDAppIfPresent: no Developer ID app found")
            return
        }
        print("realDeveloperIDAppIfPresent used \(app)")
        let info = SecStaticCodeInspector().inspect(path: exe)
        #expect(info.category == .developerID)
        #expect(info.teamID != nil)
    }

    @Test func realAppStoreAppIfPresent() {
        let candidate = installedApps.first {
            mainExecutable($0) != nil
                && FileManager.default.fileExists(atPath: "\($0)/Contents/_MASReceipt")
        }
        guard let app = candidate, let exe = mainExecutable(app) else {
            print("SKIP realAppStoreAppIfPresent: no App Store app found")
            return
        }
        print("realAppStoreAppIfPresent used \(app)")
        #expect(SecStaticCodeInspector().inspect(path: exe).category == .appStore)
    }
}

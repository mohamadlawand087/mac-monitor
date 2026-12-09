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
}

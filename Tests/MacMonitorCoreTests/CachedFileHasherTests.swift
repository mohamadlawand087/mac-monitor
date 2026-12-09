import Testing
import Foundation
@testable import MacMonitorCore

@Suite struct CachedFileHasherTests {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func bump() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    private func tempFile(_ contents: String) throws -> String {
        let dir = NSTemporaryDirectory() + "hasher-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = dir + "/f"
        try contents.write(toFile: path, atomically: false, encoding: .utf8)
        return path
    }

    @Test func unchangedFileIsNotReRead() throws {
        let path = try tempFile("abc")
        let reads = Counter()
        let hasher = CachedFileHasher { reads.bump(); return SecStaticCodeInspector.sha256(ofFileAt: $0) }
        let first = hasher.hash(path: path)
        #expect(first == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(hasher.hash(path: path) == first)
        #expect(reads.value == 1)
    }

    @Test func modifiedFileIsReHashed() throws {
        let path = try tempFile("abc")
        let reads = Counter()
        let hasher = CachedFileHasher { reads.bump(); return SecStaticCodeInspector.sha256(ofFileAt: $0) }
        let first = hasher.hash(path: path)
        try "abcd".write(toFile: path, atomically: false, encoding: .utf8)
        let second = hasher.hash(path: path)
        #expect(second != first)
        #expect(second == SecStaticCodeInspector.sha256(ofFileAt: path))
        #expect(reads.value == 2)
    }

    @Test func missingFileIsNilAndNotRead() {
        let reads = Counter()
        let hasher = CachedFileHasher { _ in reads.bump(); return "x" }
        #expect(hasher.hash(path: "/nonexistent/\(UUID().uuidString)") == nil)
        #expect(reads.value == 0)
    }

    @Test func failedReadIsNotCached() throws {
        let path = try tempFile("abc")
        let reads = Counter()
        let hasher = CachedFileHasher { _ in reads.bump(); return nil }
        #expect(hasher.hash(path: path) == nil)
        #expect(hasher.hash(path: path) == nil)
        #expect(reads.value == 2)
    }

    @Test func cacheStaysBounded() throws {
        let reads = Counter()
        let hasher = CachedFileHasher(capacity: 2) { reads.bump(); return "h-" + $0 }
        let a = try tempFile("a"), b = try tempFile("b"), c = try tempFile("c")
        for p in [a, b, c] { _ = hasher.hash(path: p) }
        #expect(hasher.count <= 2)
        _ = hasher.hash(path: c)  // most recent entry survives the eviction
        #expect(reads.value == 3)
    }
}

import Foundation
import SQLite3

public enum QuarantineReader {
    /// Largest xattr value read; anything bigger is ignored.
    static let maxXattrSize = 64 * 1024

    /// Parses `flags;hexSeconds;agent;UUID`. Nil when the flags field is not hex.
    public static func parseXattr(_ value: String) -> QuarantineInfo? {
        let parts = value.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard let flags = parts.first, !flags.isEmpty, UInt32(flags, radix: 16) != nil else { return nil }
        func field(_ i: Int) -> String? {
            guard i < parts.count else { return nil }
            let s = parts[i].trimmingCharacters(in: .whitespaces)
            return s.isEmpty ? nil : s
        }
        let date = field(1).flatMap { UInt64($0, radix: 16) }.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        return QuarantineInfo(agent: field(2), date: date, eventID: field(3), dataURL: nil, originURL: nil)
    }

    /// Looks up an event's URLs in the LaunchServices quarantine database, opened read-only.
    /// Any failure (no file, no table, no row) gives (nil, nil).
    public static func lookupURLs(eventID: String, dbPath: String) -> (data: String?, origin: String?) {
        var db: OpaquePointer?
        defer { if let db { sqlite3_close(db) } }
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { return (nil, nil) }
        sqlite3_busy_timeout(db, 250)

        var stmt: OpaquePointer?
        defer { if let stmt { sqlite3_finalize(stmt) } }
        let sql = """
            SELECT LSQuarantineDataURLString, LSQuarantineOriginURLString FROM LSQuarantineEvent
            WHERE LSQuarantineEventIdentifier = ? COLLATE NOCASE LIMIT 1
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return (nil, nil) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(stmt, 1, eventID, -1, transient) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW else { return (nil, nil) }
        func text(_ i: Int32) -> String? {
            guard sqlite3_column_type(stmt, i) != SQLITE_NULL, let p = sqlite3_column_text(stmt, i) else { return nil }
            let s = String(cString: p)
            return s.isEmpty ? nil : s
        }
        return (text(0), text(1))
    }

    /// Raw xattr bytes, without following a symlink at `path`. Nil when absent, unreadable or over 64 KiB.
    static func readXattr(path: String, name: String) -> Data? {
        let size = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard size >= 0, size <= maxXattrSize else { return nil }
        if size == 0 { return Data() }
        var buf = [UInt8](repeating: 0, count: size)
        let got = getxattr(path, name, &buf, size, 0, XATTR_NOFOLLOW)
        guard got >= 0 else { return nil }  // shrank or grew past the buffer: treat as unreadable
        return Data(buf.prefix(got))
    }

    static func hasXattr(path: String, name: String) -> Bool {
        getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    /// `kMDItemWhereFroms`: a binary plist array of strings. Non-strings are dropped.
    static func whereFroms(path: String) -> [String]? {
        guard let data = readXattr(path: path, name: "com.apple.metadata:kMDItemWhereFroms"), !data.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let array = plist as? [Any] else { return nil }
        return array.compactMap { $0 as? String }
    }
}

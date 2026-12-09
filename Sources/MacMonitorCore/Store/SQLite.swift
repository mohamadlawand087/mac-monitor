import Foundation
import SQLite3

public struct StoreError: Error, CustomStringConvertible, Sendable {
    public let code: Int32
    public let message: String
    public let context: String
    public var description: String { "sqlite error \(code) (\(context)): \(message)" }
}

enum SQLValue {
    case int(Int64)
    case double(Double)
    case text(String)
    case null

    static func opt(_ s: String?) -> SQLValue { s.map { .text($0) } ?? .null }
    static func opt(_ i: Int64?) -> SQLValue { i.map { .int($0) } ?? .null }
    static func opt(_ d: Date?) -> SQLValue { d.map { .double($0.timeIntervalSince1970) } ?? .null }
    static func date(_ d: Date) -> SQLValue { .double(d.timeIntervalSince1970) }
    static func bool(_ b: Bool) -> SQLValue { .int(b ? 1 : 0) }
}

struct SQLRow {
    let stmt: OpaquePointer

    func int(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
    func double(_ i: Int32) -> Double { sqlite3_column_double(stmt, i) }
    func bool(_ i: Int32) -> Bool { sqlite3_column_int64(stmt, i) != 0 }
    func isNull(_ i: Int32) -> Bool { sqlite3_column_type(stmt, i) == SQLITE_NULL }
    func text(_ i: Int32) -> String {
        guard let p = sqlite3_column_text(stmt, i) else { return "" }
        return String(cString: p)
    }
    func optText(_ i: Int32) -> String? { isNull(i) ? nil : text(i) }
    func optInt(_ i: Int32) -> Int64? { isNull(i) ? nil : int(i) }
    func date(_ i: Int32) -> Date { Date(timeIntervalSince1970: double(i)) }
    func optDate(_ i: Int32) -> Date? { isNull(i) ? nil : date(i) }
}

/// Thin single-connection SQLite wrapper. Not thread-safe by itself; `Store` serialises access.
final class SQLiteDB {
    private var db: OpaquePointer?

    init(path: String) throws {
        let rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        if rc != SQLITE_OK {
            let err = StoreError(code: rc, message: db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed", context: "open")
            if db != nil { sqlite3_close(db) }
            db = nil
            throw err
        }
        sqlite3_busy_timeout(db, 5000)
    }

    deinit { if let db { sqlite3_close(db) } }

    private func error(_ rc: Int32, _ context: String) -> StoreError {
        StoreError(code: rc, message: db.map { String(cString: sqlite3_errmsg($0)) } ?? "no connection", context: context)
    }

    /// Run a statement without parameters (DDL, pragmas, transaction control).
    func exec(_ sql: String) throws {
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errPtr)
        if rc != SQLITE_OK {
            let msg = errPtr.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(errPtr)
            throw StoreError(code: rc, message: msg, context: sql)
        }
    }

    private func prepare(_ sql: String, _ params: [SQLValue]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else { throw error(rc, sql) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, p) in params.enumerated() {
            let idx = Int32(i + 1)
            let brc: Int32
            switch p {
            case .int(let v): brc = sqlite3_bind_int64(stmt, idx, v)
            case .double(let v): brc = sqlite3_bind_double(stmt, idx, v)
            case .text(let v): brc = sqlite3_bind_text(stmt, idx, v, -1, transient)
            case .null: brc = sqlite3_bind_null(stmt, idx)
            }
            if brc != SQLITE_OK {
                let e = error(brc, "bind \(idx): \(sql)")
                sqlite3_finalize(stmt)
                throw e
            }
        }
        return stmt
    }

    func run(_ sql: String, _ params: [SQLValue] = []) throws {
        let stmt = try prepare(sql, params)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { throw error(rc, sql) }
    }

    func query<T>(_ sql: String, _ params: [SQLValue] = [], _ map: (SQLRow) throws -> T) throws -> [T] {
        let stmt = try prepare(sql, params)
        defer { sqlite3_finalize(stmt) }
        var out: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW { out.append(try map(SQLRow(stmt: stmt))) }
            else if rc == SQLITE_DONE { break }
            else { throw error(rc, sql) }
        }
        return out
    }

    func queryOne<T>(_ sql: String, _ params: [SQLValue] = [], _ map: (SQLRow) throws -> T) throws -> T? {
        try query(sql, params, map).first
    }

    var lastInsertRowID: Int64 { sqlite3_last_insert_rowid(db) }
    var changes: Int32 { sqlite3_changes(db) }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let v = try body()
            try exec("COMMIT")
            return v
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
}

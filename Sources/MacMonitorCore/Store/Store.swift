import Foundation
import SQLite3

public struct IdentityRecord: Sendable, Hashable {
    public var id: Int64
    public var identity: Identity
    public var firstSeen: Date
    public var known: Bool
    public var baseline: Bool
    public var isNew: Bool
}

public struct MemberEnergy: Sendable {
    public var identity: IdentityRecord
    public var total: Double
}

public struct AppEnergyRow: Sendable {
    public var groupName: String
    public var appBundlePath: String?
    public var share: Double
    public var total: Double
    public var members: [MemberEnergy]
}

public enum StartupChange: Sendable, Hashable {
    case new(id: Int64)
    case changed(id: Int64)
    case unchanged(id: Int64)
}

public struct StartupItemRecord: Sendable {
    public var id: Int64
    public var item: StartupItem
    public var identityID: Int64?
    public var firstSeen: Date
    public var changedAt: Date?
    public var removedAt: Date?
    public var known: Bool
    public var baseline: Bool
}

public struct FlagRecord: Sendable, Hashable {
    public var id: Int64
    public var reason: FlagReason
    public var title: String
    public var detail: String
    public var subjectIdentityID: Int64?
    public var subjectStartupID: Int64?
    public var createdAt: Date
    public var reviewed: Bool
}

public final class Store: @unchecked Sendable {
    private let lock = NSLock()
    private var db: SQLiteDB

    private static let rawRetention: TimeInterval = 48 * 3600
    private static let maxRetention: TimeInterval = 30 * 86400

    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            db = try Store.open(url)
        } catch let e as StoreError where Store.isCorruption(e) && FileManager.default.fileExists(atPath: url.path) {
            try Store.moveAside(url)
            db = try Store.open(url)
        }
    }

    private static func isCorruption(_ e: StoreError) -> Bool {
        e.code == SQLITE_NOTADB || e.code == SQLITE_CORRUPT || e.code == 9999
    }

    private static func open(_ url: URL) throws -> SQLiteDB {
        let db = try SQLiteDB(path: url.path)
        let mode = try db.queryOne("PRAGMA journal_mode=WAL") { $0.text(0) }
        _ = mode
        // quick_check skips index-content verification: O(N) instead of O(N log N) at every launch.
        let check = try db.queryOne("PRAGMA quick_check") { $0.text(0) }
        guard check == "ok" else {
            throw StoreError(code: 9999, message: "quick_check: \(check ?? "none")", context: "quick_check")
        }
        try db.exec("PRAGMA synchronous=NORMAL")
        try migrate(db)
        return db
    }

    private static func moveAside(_ url: URL) throws {
        let fm = FileManager.default
        let ts = Int(Date().timeIntervalSince1970)
        for suffix in ["", "-wal", "-shm"] {
            let src = url.path + suffix
            guard fm.fileExists(atPath: src) else { continue }
            let dst = "\(url.path).corrupt-\(ts)" + suffix
            try? fm.removeItem(atPath: dst)
            try fm.moveItem(atPath: src, toPath: dst)
        }
    }

    private static func migrate(_ db: SQLiteDB) throws {
        let version = try db.queryOne("PRAGMA user_version") { $0.int(0) } ?? 0
        if version < 1 { try createVersion1(db) }
        if version < 2 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS provenance (
                  identity_id INTEGER PRIMARY KEY,
                  json TEXT NOT NULL,
                  captured_at REAL NOT NULL
                );
                PRAGMA user_version = 2;
                """)
            }
        }
    }

    private static func createVersion1(_ db: SQLiteDB) throws {
        try db.transaction {
            try db.exec("""
            CREATE TABLE identities (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              key TEXT NOT NULL UNIQUE,
              kind TEXT NOT NULL,
              display_name TEXT NOT NULL,
              path TEXT NOT NULL,
              script_path TEXT,
              category TEXT NOT NULL,
              team_id TEXT,
              signer TEXT,
              app_bundle_path TEXT,
              first_seen REAL NOT NULL,
              known INTEGER NOT NULL DEFAULT 0,
              baseline INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE executables (
              path TEXT PRIMARY KEY,
              identity_id INTEGER NOT NULL REFERENCES identities(id)
            );
            CREATE TABLE samples (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              ts REAL NOT NULL,
              identity_id INTEGER NOT NULL,
              energy REAL NOT NULL
            );
            CREATE INDEX samples_ts ON samples(ts);
            CREATE TABLE samples_hourly (
              hour_start REAL NOT NULL,
              identity_id INTEGER NOT NULL,
              energy REAL NOT NULL,
              PRIMARY KEY (hour_start, identity_id)
            );
            CREATE TABLE startup_items (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              plist_path TEXT NOT NULL UNIQUE,
              label TEXT,
              program TEXT,
              arguments TEXT NOT NULL,
              run_at_load INTEGER NOT NULL,
              keep_alive INTEGER NOT NULL,
              content_hash TEXT NOT NULL,
              identity_id INTEGER,
              first_seen REAL NOT NULL,
              changed_at REAL,
              removed_at REAL,
              known INTEGER NOT NULL DEFAULT 0,
              baseline INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE flags (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              reason TEXT NOT NULL,
              title TEXT NOT NULL,
              detail TEXT NOT NULL,
              identity_id INTEGER,
              startup_id INTEGER,
              dedup_key TEXT,
              created_at REAL NOT NULL,
              reviewed INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE settings (
              key TEXT PRIMARY KEY,
              value TEXT NOT NULL
            );
            PRAGMA user_version = 1;
            """)
        }
    }

    private func locked<T>(_ body: (SQLiteDB) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(db)
    }

    // MARK: Identities

    private static let identityCols = "id, key, kind, display_name, path, script_path, category, team_id, signer, app_bundle_path, first_seen, known, baseline"

    private static func identityRecord(_ r: SQLRow, isNew: Bool = false) throws -> IdentityRecord {
        guard let kind = IdentityKind(rawValue: r.text(2)), let cat = SignatureCategory(rawValue: r.text(6)) else {
            throw StoreError(code: SQLITE_MISMATCH, message: "unknown kind/category in identities row \(r.int(0))", context: "decode identity")
        }
        let identity = Identity(key: r.text(1), kind: kind, displayName: r.text(3), path: r.text(4),
                                scriptPath: r.optText(5), category: cat, teamID: r.optText(7),
                                signer: r.optText(8), appBundlePath: r.optText(9))
        return IdentityRecord(id: r.int(0), identity: identity, firstSeen: r.date(10),
                              known: r.bool(11), baseline: r.bool(12), isNew: isNew)
    }

    public func upsertIdentity(_ identity: Identity, seenAt: Date, baseline: Bool) throws -> IdentityRecord {
        try locked { db in
            try db.transaction {
                let existing = try db.queryOne("SELECT id FROM identities WHERE key = ?", [.text(identity.key)]) { $0.int(0) }
                let id: Int64
                let isNew: Bool
                if let existing {
                    id = existing
                    isNew = false
                    try db.run("""
                        UPDATE identities SET kind=?, display_name=?, path=?, script_path=?, category=?,
                          team_id=?, signer=?, app_bundle_path=? WHERE id=?
                        """, [.text(identity.kind.rawValue), .text(identity.displayName), .text(identity.path),
                              .opt(identity.scriptPath), .text(identity.category.rawValue), .opt(identity.teamID),
                              .opt(identity.signer), .opt(identity.appBundlePath), .int(id)])
                } else {
                    try db.run("""
                        INSERT INTO identities (key, kind, display_name, path, script_path, category, team_id,
                          signer, app_bundle_path, first_seen, known, baseline)
                        VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
                        """, [.text(identity.key), .text(identity.kind.rawValue), .text(identity.displayName),
                              .text(identity.path), .opt(identity.scriptPath), .text(identity.category.rawValue),
                              .opt(identity.teamID), .opt(identity.signer), .opt(identity.appBundlePath),
                              .date(seenAt), .bool(baseline), .bool(baseline)])
                    id = db.lastInsertRowID
                    isNew = true
                }
                try db.run("INSERT OR IGNORE INTO executables (path, identity_id) VALUES (?, ?)",
                           [.text(identity.path), .int(id)])
                guard let rec = try db.queryOne("SELECT \(Store.identityCols) FROM identities WHERE id = ?", [.int(id)],
                                                { try Store.identityRecord($0, isNew: isNew) }) else {
                    throw StoreError(code: SQLITE_NOTFOUND, message: "identity vanished", context: "upsertIdentity")
                }
                return rec
            }
        }
    }

    public func identity(id: Int64) throws -> IdentityRecord? {
        try locked { db in
            try db.queryOne("SELECT \(Store.identityCols) FROM identities WHERE id = ?", [.int(id)]) {
                try Store.identityRecord($0)
            }
        }
    }

    public func markKnown(identityID: Int64) throws {
        try locked { try $0.run("UPDATE identities SET known = 1 WHERE id = ?", [.int(identityID)]) }
    }

    public func markStartupItemKnown(id: Int64) throws {
        try locked { try $0.run("UPDATE startup_items SET known = 1 WHERE id = ?", [.int(id)]) }
    }

    // MARK: Energy

    /// Stores one sample per identity. Zero scores are skipped: an idle identity adds nothing to any
    /// report, and most identities are idle in most ticks.
    public func recordEnergy(_ scores: [(identityID: Int64, score: Double)], at: Date) throws {
        let nonZero = scores.filter { $0.score != 0 }
        guard !nonZero.isEmpty else { return }
        try locked { db in
            try db.transaction {
                for s in nonZero {
                    try db.run("INSERT INTO samples (ts, identity_id, energy) VALUES (?, ?, ?)",
                               [.date(at), .int(s.identityID), .double(s.score)])
                }
            }
        }
    }

    public func energyReport(since: Date, now: Date) throws -> [AppEnergyRow] {
        try locked { db in
            let s = since.timeIntervalSince1970
            let n = now.timeIntervalSince1970
            let hourSince = (s / 3600).rounded(.down) * 3600
            let totals = try db.query("""
                SELECT identity_id, SUM(energy) FROM (
                  SELECT identity_id, energy FROM samples WHERE ts >= ? AND ts <= ?
                  UNION ALL
                  SELECT identity_id, energy FROM samples_hourly WHERE hour_start >= ? AND hour_start <= ?
                ) GROUP BY identity_id
                """, [.double(s), .double(n), .double(hourSince), .double(n)]) { ($0.int(0), $0.double(1)) }
            var groups: [String: (name: String, bundle: String?, members: [MemberEnergy])] = [:]
            for (id, total) in totals {
                guard let rec = try db.queryOne("SELECT \(Store.identityCols) FROM identities WHERE id = ?", [.int(id)],
                                                { try Store.identityRecord($0) }) else { continue }
                let bundle = rec.identity.appBundlePath
                let gkey = bundle ?? rec.identity.key
                let name: String
                if let bundle {
                    var n = URL(fileURLWithPath: bundle).lastPathComponent
                    if n.hasSuffix(".app") { n.removeLast(4) }
                    name = n
                } else {
                    name = rec.identity.displayName
                }
                var g = groups[gkey] ?? (name, bundle, [])
                g.members.append(MemberEnergy(identity: rec, total: total))
                groups[gkey] = g
            }
            let grand = groups.values.reduce(0) { $0 + $1.members.reduce(0) { $0 + $1.total } }
            let rows = groups.values.map { g -> AppEnergyRow in
                let total = g.members.reduce(0) { $0 + $1.total }
                return AppEnergyRow(groupName: g.name, appBundlePath: g.bundle,
                                    share: grand > 0 ? total / grand : 0, total: total,
                                    members: g.members.sorted { $0.total > $1.total })
            }
            return rows.sorted { $0.total != $1.total ? $0.total > $1.total : $0.groupName < $1.groupName }
        }
    }

    public func rollupAndPrune(now: Date) throws {
        try locked { db in
            try db.transaction {
                let n = now.timeIntervalSince1970
                let maxCut = n - Store.maxRetention
                let rawCut = n - Store.rawRetention
                try db.run("DELETE FROM samples WHERE ts < ?", [.double(maxCut)])
                try db.run("DELETE FROM samples_hourly WHERE hour_start < ?", [.double((maxCut / 3600).rounded(.down) * 3600)])
                try db.run("""
                    INSERT INTO samples_hourly (hour_start, identity_id, energy)
                    SELECT CAST(ts / 3600 AS INTEGER) * 3600.0, identity_id, SUM(energy)
                    FROM samples WHERE ts < ? GROUP BY 1, identity_id
                    ON CONFLICT(hour_start, identity_id) DO UPDATE SET energy = energy + excluded.energy
                    """, [.double(rawCut)])
                try db.run("DELETE FROM samples WHERE ts < ?", [.double(rawCut)])
            }
        }
    }

    // MARK: Startup items

    private static let startupCols = "id, plist_path, label, program, arguments, run_at_load, keep_alive, content_hash, identity_id, first_seen, changed_at, removed_at, known, baseline"

    private static func encodeArgs(_ a: [String]) throws -> String {
        String(decoding: try JSONEncoder().encode(a), as: UTF8.self)
    }

    public func upsertStartupItem(_ item: StartupItem, identityID: Int64?, seenAt: Date, baseline: Bool) throws -> StartupChange {
        try locked { db in
            try db.transaction {
                let args = try Store.encodeArgs(item.arguments)
                let existing = try db.queryOne("SELECT id, content_hash, removed_at FROM startup_items WHERE plist_path = ?",
                                               [.text(item.plistPath)]) { ($0.int(0), $0.text(1), $0.optDate(2)) }
                guard let (id, oldHash, removedAt) = existing else {
                    try db.run("""
                        INSERT INTO startup_items (plist_path, label, program, arguments, run_at_load, keep_alive,
                          content_hash, identity_id, first_seen, known, baseline)
                        VALUES (?,?,?,?,?,?,?,?,?,?,?)
                        """, [.text(item.plistPath), .opt(item.label), .opt(item.program), .text(args),
                              .bool(item.runAtLoad), .bool(item.keepAlive), .text(item.contentHash),
                              .opt(identityID), .date(seenAt), .bool(baseline), .bool(baseline)])
                    return .new(id: db.lastInsertRowID)
                }
                let changed = oldHash != item.contentHash
                try db.run("""
                    UPDATE startup_items SET label=?, program=?, arguments=?, run_at_load=?, keep_alive=?,
                      content_hash=?, identity_id=COALESCE(?, identity_id), removed_at=NULL,
                      changed_at=CASE WHEN ? THEN ? ELSE changed_at END
                    WHERE id=?
                    """, [.opt(item.label), .opt(item.program), .text(args), .bool(item.runAtLoad),
                          .bool(item.keepAlive), .text(item.contentHash), .opt(identityID),
                          .bool(changed && removedAt == nil), .date(seenAt), .int(id)])
                if removedAt != nil { return .new(id: id) }
                return changed ? .changed(id: id) : .unchanged(id: id)
            }
        }
    }

    public func markRemovedStartupItems(present: Set<String>, at: Date) throws -> [String] {
        try locked { db in
            try db.transaction {
                let live = try db.query("SELECT id, plist_path FROM startup_items WHERE removed_at IS NULL ORDER BY id") {
                    ($0.int(0), $0.text(1))
                }
                var removed: [String] = []
                for (id, path) in live where !present.contains(path) {
                    try db.run("UPDATE startup_items SET removed_at = ? WHERE id = ?", [.date(at), .int(id)])
                    removed.append(path)
                }
                return removed
            }
        }
    }

    private static func startupRecord(_ r: SQLRow) throws -> StartupItemRecord {
        let args = try JSONDecoder().decode([String].self, from: Data(r.text(4).utf8))
        let item = StartupItem(plistPath: r.text(1), label: r.optText(2), program: r.optText(3),
                               arguments: args, runAtLoad: r.bool(5), keepAlive: r.bool(6),
                               contentHash: r.text(7))
        return StartupItemRecord(id: r.int(0), item: item, identityID: r.optInt(8), firstSeen: r.date(9),
                                 changedAt: r.optDate(10), removedAt: r.optDate(11),
                                 known: r.bool(12), baseline: r.bool(13))
    }

    public func startupItems() throws -> [StartupItemRecord] {
        try locked { db in
            try db.query("SELECT \(Store.startupCols) FROM startup_items ORDER BY id", [], Store.startupRecord)
        }
    }

    /// Startup items whose program resolved to this identity.
    public func startupItems(forIdentityID identityID: Int64) throws -> [StartupItemRecord] {
        try locked { db in
            try db.query("SELECT \(Store.startupCols) FROM startup_items WHERE identity_id = ? ORDER BY id",
                         [.int(identityID)], Store.startupRecord)
        }
    }

    // MARK: Provenance

    /// Stores what was captured at first sight. The first capture wins; later saves are ignored.
    public func saveProvenance(identityID: Int64, _ p: CapturedProvenance) throws {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        enc.outputFormatting = .sortedKeys
        let json = String(decoding: try enc.encode(p), as: UTF8.self)
        try locked {
            try $0.run("INSERT OR IGNORE INTO provenance (identity_id, json, captured_at) VALUES (?, ?, ?)",
                       [.int(identityID), .text(json), .date(p.capturedAt)])
        }
    }

    /// The stored capture, or nil when none exists or it no longer decodes.
    public func provenance(identityID: Int64) throws -> CapturedProvenance? {
        guard let json = try locked({
            try $0.queryOne("SELECT json FROM provenance WHERE identity_id = ?", [.int(identityID)]) { $0.text(0) }
        }) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        return try? dec.decode(CapturedProvenance.self, from: Data(json.utf8))
    }

    // MARK: Flags

    public func addFlag(reason: FlagReason, title: String, detail: String, identityID: Int64?, startupID: Int64?,
                        dedupKey: String? = nil, at: Date) throws -> FlagRecord? {
        try locked { db in
            try db.transaction {
                let dup = try db.queryOne("""
                    SELECT id FROM flags WHERE reason = ? AND identity_id IS ? AND startup_id IS ? AND dedup_key IS ?
                    LIMIT 1
                    """, [.text(reason.rawValue), .opt(identityID), .opt(startupID), .opt(dedupKey)]) { $0.int(0) }
                if dup != nil { return nil }
                try db.run("""
                    INSERT INTO flags (reason, title, detail, identity_id, startup_id, dedup_key, created_at, reviewed)
                    VALUES (?,?,?,?,?,?,?,0)
                    """, [.text(reason.rawValue), .text(title), .text(detail), .opt(identityID),
                          .opt(startupID), .opt(dedupKey), .date(at)])
                return FlagRecord(id: db.lastInsertRowID, reason: reason, title: title, detail: detail,
                                  subjectIdentityID: identityID, subjectStartupID: startupID,
                                  createdAt: at, reviewed: false)
            }
        }
    }

    public func flags(includeReviewed: Bool) throws -> [FlagRecord] {
        try locked { db in
            try db.query("""
                SELECT id, reason, title, detail, identity_id, startup_id, created_at, reviewed FROM flags
                WHERE (? OR reviewed = 0) ORDER BY created_at DESC, id DESC
                """, [.bool(includeReviewed)]) { r in
                guard let reason = FlagReason(rawValue: r.text(1)) else {
                    throw StoreError(code: SQLITE_MISMATCH, message: "unknown flag reason \(r.text(1))", context: "decode flag")
                }
                return FlagRecord(id: r.int(0), reason: reason, title: r.text(2), detail: r.text(3),
                                  subjectIdentityID: r.optInt(4), subjectStartupID: r.optInt(5),
                                  createdAt: r.date(6), reviewed: r.bool(7))
            }
        }
    }

    public func setReviewed(flagID: Int64) throws {
        try locked { try $0.run("UPDATE flags SET reviewed = 1 WHERE id = ?", [.int(flagID)]) }
    }

    // MARK: Settings

    public func setting(_ key: String) throws -> String? {
        try locked { try $0.queryOne("SELECT value FROM settings WHERE key = ?", [.text(key)]) { $0.text(0) } }
    }

    public func setSetting(_ key: String, _ value: String?) throws {
        try locked { db in
            if let value {
                try db.run("INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                           [.text(key), .text(value)])
            } else {
                try db.run("DELETE FROM settings WHERE key = ?", [.text(key)])
            }
        }
    }
}

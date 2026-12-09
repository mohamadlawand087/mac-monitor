import Testing
import Foundation
@testable import MacMonitorCore

private func tempURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("macmon-\(UUID().uuidString)")
        .appendingPathComponent("monitor.sqlite")
}

private func ident(_ key: String, app: String? = nil) -> Identity {
    Identity(key: key, kind: .signed, displayName: key, path: "/bin/\(key)",
             category: .developerID, teamID: "T", signer: "S", appBundlePath: app)
}

private func startup(_ path: String, hash: String) -> StartupItem {
    StartupItem(plistPath: path, label: "l", program: "/bin/x", arguments: ["a"],
                runAtLoad: true, keepAlive: false, contentHash: hash)
}

@Test func upsertIdentityReportsNewOnlyOnce() throws {
    let s = try Store(url: tempURL())
    let t = Date()
    let a = try s.upsertIdentity(ident("a"), seenAt: t, baseline: false)
    let b = try s.upsertIdentity(ident("a"), seenAt: t.addingTimeInterval(5), baseline: true)
    #expect(a.isNew)
    #expect(!b.isNew)
    #expect(a.id == b.id)
    #expect(!b.baseline && !b.known)
    #expect(b.identity == ident("a"))
}

@Test func baselineInsertSetsKnown() throws {
    let s = try Store(url: tempURL())
    let a = try s.upsertIdentity(ident("a"), seenAt: Date(), baseline: true)
    #expect(a.baseline && a.known)
    let i = try s.upsertStartupItem(startup("/p", hash: "a"), identityID: nil, seenAt: Date(), baseline: true)
    guard case .new(let id) = i else { Issue.record("not new"); return }
    let rec = try #require(try s.startupItems().first { $0.id == id })
    #expect(rec.known && rec.baseline)
}

@Test func energyReportGroupsHelpersUnderApp() throws {
    let s = try Store(url: tempURL())
    let now = Date()
    let h1 = try s.upsertIdentity(ident("h1", app: "/Applications/Chrome.app"), seenAt: now, baseline: false)
    let h2 = try s.upsertIdentity(ident("h2", app: "/Applications/Chrome.app"), seenAt: now, baseline: false)
    let sa = try s.upsertIdentity(ident("solo"), seenAt: now, baseline: false)
    try s.recordEnergy([(h1.id, 3), (h2.id, 2), (sa.id, 5)], at: now.addingTimeInterval(-60))
    let rows = try s.energyReport(since: now.addingTimeInterval(-3600), now: now)
    #expect(rows.count == 2)
    let chrome = try #require(rows.first { $0.appBundlePath == "/Applications/Chrome.app" })
    #expect(chrome.groupName == "Chrome")
    #expect(chrome.total == 5)
    #expect(chrome.members.count == 2)
    #expect(rows.allSatisfy { $0.share == 0.5 })
}

@Test func startupItemNewChangedUnchanged() throws {
    let s = try Store(url: tempURL())
    let t = Date()
    guard case .new(let id) = try s.upsertStartupItem(startup("/p", hash: "a"), identityID: nil, seenAt: t, baseline: false)
    else { Issue.record("expected new"); return }
    #expect(try s.upsertStartupItem(startup("/p", hash: "a"), identityID: nil, seenAt: t, baseline: false) == .unchanged(id: id))
    #expect(try s.upsertStartupItem(startup("/p", hash: "b"), identityID: nil, seenAt: t, baseline: false) == .changed(id: id))
    let rec = try #require(try s.startupItems().first)
    #expect(rec.item.contentHash == "b" && rec.changedAt != nil)
}

@Test func removedItemsReported() throws {
    let s = try Store(url: tempURL())
    let t = Date()
    _ = try s.upsertStartupItem(startup("/p1", hash: "a"), identityID: nil, seenAt: t, baseline: false)
    _ = try s.upsertStartupItem(startup("/p2", hash: "a"), identityID: nil, seenAt: t, baseline: false)
    #expect(try s.markRemovedStartupItems(present: ["/p1"], at: t) == ["/p2"])
    #expect(try s.markRemovedStartupItems(present: ["/p1"], at: t) == [])
    // reappearing counts as new
    let r = try s.upsertStartupItem(startup("/p2", hash: "a"), identityID: nil, seenAt: t, baseline: false)
    if case .new = r {} else { Issue.record("expected new on reappearance") }
}

@Test func flagsDeduplicate() throws {
    let s = try Store(url: tempURL())
    let t = Date()
    let a = try s.upsertIdentity(ident("a"), seenAt: t, baseline: false)
    let f1 = try s.addFlag(reason: .newIdentity, title: "t", detail: "d", identityID: a.id, startupID: nil, at: t)
    let f2 = try s.addFlag(reason: .newIdentity, title: "t", detail: "d", identityID: a.id, startupID: nil, at: t)
    #expect(f1 != nil && f2 == nil)
    try s.setReviewed(flagID: f1!.id)
    #expect(try s.addFlag(reason: .newIdentity, title: "t", detail: "d", identityID: a.id, startupID: nil, at: t) == nil)
    #expect(try s.flags(includeReviewed: false).isEmpty)
    #expect(try s.flags(includeReviewed: true).count == 1)
    // dedupKey distinguishes
    #expect(try s.addFlag(reason: .changedStartupItem, title: "t", detail: "d", identityID: nil, startupID: 1, dedupKey: "h1", at: t) != nil)
    #expect(try s.addFlag(reason: .changedStartupItem, title: "t", detail: "d", identityID: nil, startupID: 1, dedupKey: "h2", at: t) != nil)
    #expect(try s.addFlag(reason: .changedStartupItem, title: "t", detail: "d", identityID: nil, startupID: 1, dedupKey: "h2", at: t) == nil)
}

@Test func rollupKeepsTotals() throws {
    let s = try Store(url: tempURL())
    let now = Date()
    let a = try s.upsertIdentity(ident("a"), seenAt: now, baseline: false)
    try s.recordEnergy([(a.id, 2.0)], at: now.addingTimeInterval(-72 * 3600))
    try s.recordEnergy([(a.id, 3.0)], at: now.addingTimeInterval(-71.5 * 3600))
    try s.recordEnergy([(a.id, 7.0)], at: now.addingTimeInterval(-31 * 86400))
    try s.rollupAndPrune(now: now)
    let rows = try s.energyReport(since: now.addingTimeInterval(-80 * 3600), now: now)
    #expect(rows.first?.total == 5.0)
    let all = try s.energyReport(since: now.addingTimeInterval(-40 * 86400), now: now)
    #expect(all.first?.total == 5.0)
    // recent raw samples are untouched
    try s.recordEnergy([(a.id, 1.0)], at: now.addingTimeInterval(-3600))
    try s.rollupAndPrune(now: now)
    #expect(try s.energyReport(since: now.addingTimeInterval(-80 * 3600), now: now).first?.total == 6.0)
}

@Test func settingsRoundTrip() throws {
    let s = try Store(url: tempURL())
    #expect(try s.setting("k") == nil)
    try s.setSetting("k", "v")
    try s.setSetting("k", "w")
    #expect(try s.setting("k") == "w")
    try s.setSetting("k", nil)
    #expect(try s.setting("k") == nil)
}

@Test func corruptDatabaseIsMovedAsideAndRecreated() throws {
    let url = tempURL()
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 0x41, count: 4096).write(to: url)
    let s = try Store(url: url)
    try s.setSetting("k", "v")
    #expect(try s.setting("k") == "v")
    let names = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
    #expect(names.contains { $0.hasPrefix("monitor.sqlite.corrupt-") })
}

@Test func reopenPersists() throws {
    let url = tempURL()
    do { let s = try Store(url: url); try s.setSetting("k", "v") }
    let s2 = try Store(url: url)
    #expect(try s2.setting("k") == "v")
}

// MARK: Provenance

private func prov(_ t: TimeInterval, agent: String) -> CapturedProvenance {
    CapturedProvenance(capturedAt: Date(timeIntervalSince1970: t), parentChain: [ParentLink(pid: 1, path: nil, name: "launchd")],
                       quarantine: QuarantineInfo(agent: agent, date: Date(timeIntervalSince1970: t - 60), eventID: nil,
                                                  dataURL: nil, originURL: nil),
                       whereFroms: ["https://example.com"], hasProvenanceXattr: true, homebrew: nil,
                       fileCreated: Date(timeIntervalSince1970: 5), fileModified: nil,
                       onSealedSystemVolume: false, appStore: false)
}

@Test func provenanceFirstCaptureWins() throws {
    let s = try Store(url: tempURL())
    let a = try s.upsertIdentity(ident("a"), seenAt: Date(), baseline: false)
    #expect(try s.provenance(identityID: a.id) == nil)
    try s.saveProvenance(identityID: a.id, prov(1_700_000_000, agent: "first"))
    try s.saveProvenance(identityID: a.id, prov(1_700_000_100, agent: "second"))
    #expect(try s.provenance(identityID: a.id) == prov(1_700_000_000, agent: "first"))
}

@Test func provenanceDecodeFailureIsNil() throws {
    let url = tempURL()
    let s = try Store(url: url)
    try SQLiteDB(path: url.path).exec("INSERT INTO provenance (identity_id, json, captured_at) VALUES (7, 'not json', 0)")
    #expect(try s.provenance(identityID: 7) == nil)
}

@Test func version1DatabaseGainsProvenanceTable() throws {
    let url = tempURL()
    _ = try Store(url: url)
    let raw = try SQLiteDB(path: url.path)
    try raw.exec("DROP TABLE provenance; PRAGMA user_version = 1;")
    let s = try Store(url: url)
    try s.saveProvenance(identityID: 1, prov(1, agent: "x"))
    #expect(try s.provenance(identityID: 1)?.quarantine?.agent == "x")
    #expect(try SQLiteDB(path: url.path).queryOne("PRAGMA user_version") { $0.int(0) } == 2)
}

@Test func identityByID() throws {
    let s = try Store(url: tempURL())
    let a = try s.upsertIdentity(ident("a", app: "/Applications/A.app"), seenAt: Date(timeIntervalSince1970: 9), baseline: false)
    let got = try #require(try s.identity(id: a.id))
    #expect(got.identity == a.identity && got.firstSeen == a.firstSeen && !got.isNew)
    #expect(try s.identity(id: 999) == nil)
}

@Test func startupItemsForIdentity() throws {
    let s = try Store(url: tempURL())
    let a = try s.upsertIdentity(ident("a"), seenAt: Date(), baseline: false)
    let b = try s.upsertIdentity(ident("b"), seenAt: Date(), baseline: false)
    _ = try s.upsertStartupItem(startup("/p1", hash: "1"), identityID: a.id, seenAt: Date(), baseline: false)
    _ = try s.upsertStartupItem(startup("/p2", hash: "2"), identityID: b.id, seenAt: Date(), baseline: false)
    _ = try s.upsertStartupItem(startup("/p3", hash: "3"), identityID: a.id, seenAt: Date(), baseline: false)
    _ = try s.upsertStartupItem(startup("/p4", hash: "4"), identityID: nil, seenAt: Date(), baseline: false)
    #expect(try s.startupItems(forIdentityID: a.id).map(\.item.plistPath) == ["/p1", "/p3"])
    #expect(try s.startupItems(forIdentityID: b.id).map(\.item.plistPath) == ["/p2"])
    #expect(try s.startupItems(forIdentityID: 999).isEmpty)
}

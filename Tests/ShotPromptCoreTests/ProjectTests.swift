import SQLite3
import XCTest
@testable import ShotPromptCore

final class ProjectTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = try makeTempDir(self)
    }

    // A folder that exists, for a project root.
    func folder(_ name: String) throws -> String {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    func makeDB(_ statements: [String]) throws -> String {
        let path = dir.appendingPathComponent("state.sqlite").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        for sql in statements {
            var err: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
                XCTFail("\(sql): \(String(cString: err!))")
            }
        }
        return path
    }

    let schema = [
        """
        CREATE TABLE projection_projects (project_id TEXT PRIMARY KEY, title TEXT, workspace_root TEXT,
            pinned_at TEXT, archived_at TEXT, deleted_at TEXT)
        """,
        "CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT, project_id TEXT, updated_at TEXT)",
    ]

    func project(_ id: String, _ title: String?, _ root: String?, pinned: String? = nil,
                 archived: String? = nil, deleted: String? = nil) -> String {
        func q(_ s: String?) -> String { s.map { "'\($0)'" } ?? "NULL" }
        return "INSERT INTO projection_projects VALUES ('\(id)', \(q(title)), \(q(root)), "
            + "\(q(pinned)), \(q(archived)), \(q(deleted)))"
    }

    func thread(_ project: String, _ updated: String) -> String {
        "INSERT INTO orchestration_v2_projection_threads VALUES ('\(UUID())', '\(project)', '\(updated)')"
    }

    func testOrderingAndFiltering() throws {
        let path = try makeDB(schema + [
            // No threads: after everything with activity, then by title ignoring case.
            project("quiet-b", "beta", try folder("beta")),
            project("quiet-a", "Alpha", try folder("alpha")),
            // Activity: latest first.
            project("old", "Old", try folder("old")),
            thread("old", "2026-01-01"),
            project("recent", "Recent", try folder("recent")),
            thread("recent", "2026-03-01"),
            thread("recent", "2025-01-01"),
            // Pinned beats any activity.
            project("pinned", "Pinned", try folder("pinned"), pinned: "2026-01-01"),
            // Left out.
            project("archived", "Archived", try folder("archived"), archived: "2026-01-01"),
            thread("archived", "2027-01-01"),
            project("deleted", "Deleted", try folder("deleted"), deleted: "2026-01-01"),
            project("gone", "Gone", dir.appendingPathComponent("gone").path),
            thread("gone", "2027-01-01"),
            project("no-title", nil, try folder("nt")),
            project("no-root", "No root", nil),
        ])
        XCTAssertEqual(loadProjects(databasePath: path).map(\.title),
                       ["Pinned", "Recent", "Old", "Alpha", "beta"])
        XCTAssertEqual(loadProjects(databasePath: path).first?.root, dir.appendingPathComponent("pinned").path)
    }

    func testMissingDatabase() {
        XCTAssertEqual(loadProjects(databasePath: dir.appendingPathComponent("none.sqlite").path), [])
    }

    func testDatabaseWithoutTables() throws {
        XCTAssertEqual(loadProjects(databasePath: try makeDB(["CREATE TABLE other (x)"])), [])
    }

    func testOpensReadOnly() throws {
        let path = try makeDB(schema + [project("a", "A", try folder("a"))])
        _ = loadProjects(databasePath: path)
        // The file is untouched: no journal or WAL left behind by a writer.
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + "-wal"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + "-journal"))
    }
}

final class PickerTests: XCTestCase {
    func titles(_ e: [PickerEntry]) -> [String] { e.map(\.name) }

    func testDefaultProjectMovesFirst() {
        let projects = [Project(title: "A", root: "/w/a"), Project(title: "B", root: "/w/b")]
        let e = pickerEntries(projects: projects, defaultRoot: "/w/b/")
        XCTAssertEqual(titles(e), ["B", "A"])
        XCTAssertEqual(e.map(\.root), ["/w/b", "/w/a"])
    }

    func testDefaultFolderAddedWhenNotAProject() {
        let e = pickerEntries(projects: [Project(title: "A", root: "/w/a")], defaultRoot: "/w/x/../vault")
        XCTAssertEqual(e.first, PickerEntry(name: "vault", root: "/w/vault", toolTip: "/w/vault"))
        XCTAssertEqual(titles(e), ["vault", "A"])
    }

    func testDuplicateTitlesGetParentFolder() {
        let projects = [
            Project(title: "app", root: "/work/ovou/app"),
            Project(title: "app", root: "/work/personal/app"),
            Project(title: "solo", root: "/work/solo"),
        ]
        let e = pickerEntries(projects: projects, defaultRoot: "/work/solo")
        XCTAssertEqual(titles(e), ["solo", "app · ovou", "app · personal"])
    }

    func testDefaultFolderNameCanCollide() {
        let e = pickerEntries(projects: [Project(title: "notes", root: "/a/notes")], defaultRoot: "/b/notes")
        XCTAssertEqual(titles(e), ["notes · b", "notes · a"])
    }

    func testToolTipAbbreviatesHome() {
        let root = NSHomeDirectory() + "/code/x"
        let e = pickerEntries(projects: [Project(title: "x", root: root)], defaultRoot: root)
        XCTAssertEqual(e.first?.toolTip, "~/code/x")
    }
}

final class ThreadTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = try makeTempDir(self)
    }

    func makeDB(_ statements: [String]) throws -> String {
        let path = dir.appendingPathComponent("state.sqlite").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        for sql in statements {
            var err: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
                XCTFail("\(sql): \(String(cString: err!))")
            }
        }
        return path
    }

    let schema = [
        """
        CREATE TABLE projection_projects (project_id TEXT PRIMARY KEY, title TEXT, workspace_root TEXT,
            pinned_at TEXT, archived_at TEXT, deleted_at TEXT)
        """,
        """
        CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT, project_id TEXT, title TEXT,
            updated_at TEXT, archived_at TEXT, deleted_at TEXT, payload_json TEXT)
        """,
        "INSERT INTO projection_projects VALUES ('p', 'app', '/w/app', NULL, NULL, NULL)",
        "INSERT INTO projection_projects VALUES ('gone', 'Gone', '/w/gone', NULL, NULL, '2026-01-01')",
    ]

    func thread(_ id: String, _ title: String?, updated: String, project: String = "p",
                payload: String = "{}", archived: Bool = false, deleted: Bool = false) -> String {
        let t = title.map { "'\($0)'" } ?? "NULL"
        return "INSERT INTO orchestration_v2_projection_threads VALUES ('\(id)', '\(project)', \(t), "
            + "'\(updated)', \(archived ? "'x'" : "NULL"), \(deleted ? "'x'" : "NULL"), '\(payload)')"
    }

    func testOpenThreadsNewestFirst() throws {
        let path = try makeDB(schema + [
            thread("old", "Old one", updated: "2026-01-01", payload: #"{"snoozedUntil":"2099-01-01"}"#),
            thread("new", "New one", updated: "2026-03-01"),
            thread("fork", "A fork", updated: "2026-02-01",
                   payload: #"{"lineage":{"relationshipToParent":"fork"},"settledAt":null}"#),
            // Left out.
            thread("settled", "Settled", updated: "2027-01-01", payload: #"{"settledAt":"2026-01-02"}"#),
            thread("sub", "Subagent", updated: "2027-01-01",
                   payload: #"{"lineage":{"relationshipToParent":"subagent"}}"#),
            thread("child", "Delegated", updated: "2027-01-01", payload: #"{"delegatedFrom":{}}"#),
            thread("step", "Workflow", updated: "2027-01-01", payload: #"{"lineage":{"workflowStep":true}}"#),
            thread("gone", "Moved", updated: "2027-01-01", payload: #"{"handoff":{"state":"departed"}}"#),
            thread("side", "Side chat", updated: "2027-01-01", payload: #"{"lineage":{"sideChat":true}}"#),
            thread("arch", "Archived", updated: "2027-01-01", archived: true),
            thread("del", "Deleted", updated: "2027-01-01", deleted: true),
            thread("orphan", "Deleted project", updated: "2027-01-01", project: "gone"),
            thread("bad", "Bad payload", updated: "2027-01-01", payload: "not json"),
            thread("untitled", nil, updated: "2027-01-01"),
        ])
        let threads = loadThreads(databasePath: path)
        let catalog = loadThreads(databasePath: path, limit: -1, includeSettled: true)
        XCTAssertEqual(catalog.map(\.id), ["settled", "new", "fork", "old"])
        XCTAssertEqual(catalog.map(\.state), [.settled, .active, .active, .snoozed])
        XCTAssertEqual(threads.map(\.id), ["new", "fork", "old"])
        XCTAssertEqual(threads.first, OpenThread(id: "new", title: "New one", project: "app"))
        XCTAssertEqual(loadThreads(databasePath: path, limit: 1).map(\.id), ["new"])
    }

    func testActivityTime() throws {
        let path = try makeDB(schema + [
            thread("timed", "Timed", updated: "2026-03-01T10:00:00.500Z"),
            thread("plain", "Plain", updated: "2026-01-01"),
        ])
        let threads = loadThreads(databasePath: path)
        XCTAssertEqual(threads.map(\.id), ["timed", "plain"])
        XCTAssertNotNil(threads[0].updatedAt)
        XCTAssertEqual(threads[0].updatedAt, parseT3Date("2026-03-01T10:00:00.500Z"))
        XCTAssertNil(threads[1].updatedAt)
    }

    func testMissingDatabaseOrTables() throws {
        XCTAssertEqual(loadThreads(databasePath: dir.appendingPathComponent("none.sqlite").path), [])
        XCTAssertEqual(loadThreads(databasePath: try makeDB(["CREATE TABLE other (x)"])), [])
    }

    func testSQLiteCacheInvalidationWALEvictionAndSnoozeExpiry() throws {
        // Unreadable file hits sqlite3_open_v2 failure after stat succeeds.
        let locked = dir.appendingPathComponent("unreadable.sqlite").path
        try Data("x".utf8).write(to: URL(fileURLWithPath: locked))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked) }
        XCTAssertEqual(loadProjects(databasePath: locked), [])

        // WAL mode DB with a thread whose snooze expires while cached.
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let soon = iso.string(from: Date().addingTimeInterval(0.35))
        let walPath = dir.appendingPathComponent("wal.sqlite").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(walPath, &db), SQLITE_OK)
        for sql in ["PRAGMA journal_mode=WAL;"] + schema + [
            thread("s1", "Soon active", updated: "2026-03-01T10:00:00Z", payload: #"{"snoozedUntil":"\#(soon)"}"#),
            thread("done", "Settled", updated: "2026-03-02T10:00:00Z", payload: #"{"settledAt":"2026-03-02T11:00:00Z"}"#),
        ] {
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, sql)
        }
        // Keep writer open so -wal exists while reading.
        let full1 = loadThreads(databasePath: walPath, limit: -1, includeSettled: true)
        let full2 = loadThreads(databasePath: walPath, limit: -1, includeSettled: true)
        XCTAssertEqual(full1, full2)
        XCTAssertEqual(full1.first(where: { $0.id == "s1" })?.state, .snoozed)

        // Active slice derived from cached full catalog (both limited and unlimited), then cache hit.
        let act1 = loadThreads(databasePath: walPath, limit: 10, includeSettled: false)
        let act2 = loadThreads(databasePath: walPath, limit: 10, includeSettled: false)
        XCTAssertEqual(act1.map(\.id), ["s1"])
        XCTAssertEqual(act1, act2)
        let actAll = loadThreads(databasePath: walPath, limit: -1, includeSettled: false)
        XCTAssertEqual(actAll.map(\.id), ["s1"])
        // Limited includeSettled path.
        let limSettled = loadThreads(databasePath: walPath, limit: 1, includeSettled: true)
        XCTAssertEqual(limSettled.map(\.id), ["done"])

        // After snooze expires, cached snapshot resolves live state to .active.
        Thread.sleep(forTimeInterval: 0.45)
        let afterExpiry = loadThreads(databasePath: walPath, limit: -1, includeSettled: false)
        XCTAssertEqual(afterExpiry.first?.state, .active)
        sqlite3_close(db)

        // LRU eviction when more than 4 distinct DBs are opened.
        for i in 0..<6 {
            let p = dir.appendingPathComponent("lru-\(i).sqlite").path
            var d: OpaquePointer?
            XCTAssertEqual(sqlite3_open(p, &d), SQLITE_OK)
            for sql in schema + [thread("t\(i)", "T\(i)", updated: "2026-03-01T10:00:00Z")] {
                XCTAssertEqual(sqlite3_exec(d, sql, nil, nil, nil), SQLITE_OK)
            }
            sqlite3_close(d)
            XCTAssertEqual(loadThreads(databasePath: p).map(\.id), ["t\(i)"])
        }
    }
}

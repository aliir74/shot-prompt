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

    func project(
        _ id: String, _ title: String?, _ root: String?, pinned: String? = nil,
        archived: String? = nil, deleted: String? = nil
    ) -> String {
        func q(_ s: String?) -> String { s.map { "'\($0)'" } ?? "NULL" }
        return "INSERT INTO projection_projects VALUES ('\(id)', \(q(title)), \(q(root)), "
            + "\(q(pinned)), \(q(archived)), \(q(deleted)))"
    }

    func thread(_ project: String, _ updated: String) -> String {
        "INSERT INTO orchestration_v2_projection_threads VALUES ('\(UUID())', '\(project)', '\(updated)')"
    }

    func testOrderingAndFiltering() throws {
        let path = try makeDB(
            schema + [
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
        XCTAssertEqual(
            loadProjects(databasePath: path).map(\.title),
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

    func thread(
        _ id: String, _ title: String?, updated: String, project: String = "p",
        payload: String = "{}", archived: Bool = false, deleted: Bool = false
    ) -> String {
        let t = title.map { "'\($0)'" } ?? "NULL"
        return "INSERT INTO orchestration_v2_projection_threads VALUES ('\(id)', '\(project)', \(t), "
            + "'\(updated)', \(archived ? "'x'" : "NULL"), \(deleted ? "'x'" : "NULL"), '\(payload)')"
    }

    func testOpenThreadsNewestFirst() throws {
        let path = try makeDB(
            schema + [
                thread("old", "Old one", updated: "2026-01-01", payload: #"{"snoozedUntil":"2099-01-01"}"#),
                thread("new", "New one", updated: "2026-03-01"),
                thread(
                    "fork", "A fork", updated: "2026-02-01",
                    payload: #"{"lineage":{"relationshipToParent":"fork"},"settledAt":null}"#),
                // Left out.
                thread("settled", "Settled", updated: "2027-01-01", payload: #"{"settledAt":"2026-01-02"}"#),
                thread(
                    "sub", "Subagent", updated: "2027-01-01",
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
        let path = try makeDB(
            schema + [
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
}

extension ThreadTests {
    func testIndexTracksWALSwapsRemovalsAndDatabaseReplacement() throws {
        let sql =
            schema + [
                thread("a", "Spruce", updated: "2026-02-01"),
                thread("b", "Lavender", updated: "2026-02-02", payload: #"{"settledAt":"2026-03-01"}"#),
            ]
        let path = try makeDB(["PRAGMA journal_mode=WAL"] + sql)
        let catalog = ThreadCatalog(databasePath: path)
        func hit() throws -> OpenThread {
            try XCTUnwrap(catalog.index()?.search("lavender").results(ids: []).first)
        }
        let selected = try hit()
        XCTAssertEqual(selected.id, "b")
        XCTAssertEqual(try hit(), selected)
        XCTAssertEqual(validateThread(selected, databasePath: path), .current)
        XCTAssertEqual(loadThreads(databasePath: path, including: "b").map(\.id), ["a", "b"])
        XCTAssertEqual(loadThreads(databasePath: path, including: "a").map(\.id), ["a"])
        _ = try makeDB([
            "UPDATE orchestration_v2_projection_threads SET title = CASE thread_id WHEN 'a' THEN 'Lavender' ELSE 'Spruce' END"
        ])
        XCTAssertEqual(validateThread(selected, databasePath: path), .changed)
        XCTAssertEqual(loadThreads(databasePath: path, including: "b").last?.title, "Spruce")
        let replacement = try hit()
        XCTAssertEqual(replacement.id, "a")
        _ = try makeDB(["UPDATE projection_projects SET title = 'Other'"])
        XCTAssertEqual(validateThread(replacement, databasePath: path), .changed)
        XCTAssertEqual(try hit().project, "Other")
        _ = try makeDB(["UPDATE orchestration_v2_projection_threads SET deleted_at = 'now'"])
        XCTAssertTrue(loadThreads(databasePath: path, including: "b").isEmpty)
        XCTAssertEqual(readCatalogThreads(databasePath: path, including: "b"), [])
        XCTAssertEqual(catalog.index()?.search("lavender").results(ids: []), [])
        XCTAssertEqual(validateThread(replacement, databasePath: path), .changed)
        // Checkpoint before replacing the file. Pairing a different main
        // database with an old WAL is an invalid SQLite restore.
        _ = try makeDB(["PRAGMA wal_checkpoint(TRUNCATE)"])
        // Replace the entire database, not just its contents.
        let another = try makeTempDir(self).appendingPathComponent("fresh.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(another.path, &db), SQLITE_OK)
        for statement in sql { XCTAssertEqual(sqlite3_exec(db, statement, nil, nil, nil), SQLITE_OK) }
        sqlite3_close(db)
        XCTAssertEqual(rename(another.path, path), 0)
        XCTAssertEqual(try hit().id, "b")
    }

    func testThreadValidationWaitsForBriefLocksAndDistinguishesFailedReads() throws {
        let path = try makeDB(["PRAGMA journal_mode=DELETE"] + schema + [thread("a", "Review", updated: "2026-02-01")])
        let row = try XCTUnwrap(loadThreads(databasePath: path).first)
        let ready = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(db, "BEGIN EXCLUSIVE", nil, nil, nil), SQLITE_OK)
            ready.signal()
            Thread.sleep(forTimeInterval: 0.12)
            XCTAssertEqual(sqlite3_exec(db, "ROLLBACK", nil, nil, nil), SQLITE_OK)
            sqlite3_close(db)
            done.signal()
        }
        XCTAssertEqual(ready.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(validateThread(row, databasePath: path), .current)
        XCTAssertEqual(done.wait(timeout: .now() + 3), .success)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "BEGIN EXCLUSIVE", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(validateThread(row, databasePath: path), .unavailable)
        XCTAssertNil(readCatalogThreads(databasePath: path, including: row.id))
        XCTAssertEqual(sqlite3_exec(db, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(readCatalogThreads(databasePath: path, including: row.id), [row])
    }

    func testCatalogDoesNotAcceptUnreadableOrMissingData() throws {
        let path = dir.appendingPathComponent("missing").path
        XCTAssertNil(ThreadCatalog(databasePath: path).index())
        XCTAssertEqual(validateThread(OpenThread(id: "a", title: "T", project: "P"), databasePath: path), .unavailable)
        XCTAssertNil(ThreadCatalog(databasePath: try makeDB(["CREATE TABLE other (x)"])).index())
        let invalid = dir.appendingPathComponent("invalid")
        try Data(repeating: 123, count: 1024).write(to: invalid)
        XCTAssertNil(ThreadCatalog(databasePath: invalid.path).index())
    }
}

extension ThreadTests {
    func testFailureReadingSelectedSettledThreadInvalidatesPartialCatalog() throws {
        // The active list reads successfully. Only the second lookup hits a damaged row.
        let path = try makeDB(
            schema + [
                thread("active", "Open", updated: "2026-02-01"),
                thread("old", "Closed", updated: "2026-01-01", payload: #"{"settledAt":"2026-01-02"}"#),
                "ALTER TABLE orchestration_v2_projection_threads RENAME TO raw_threads",
                """
                CREATE VIEW orchestration_v2_projection_threads AS
                SELECT thread_id, project_id, title, archived_at, deleted_at, payload_json,
                       CASE WHEN thread_id = 'old' THEN json_extract('invalid', '$.date')
                            ELSE updated_at END AS updated_at
                FROM raw_threads
                """,
            ])
        XCTAssertEqual(readCatalogThreads(databasePath: path)?.map(\.id), ["active"])
        XCTAssertNil(readCatalogThreads(databasePath: path, including: "old"))
    }
}

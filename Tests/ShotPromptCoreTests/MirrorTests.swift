import Foundation
import SQLite3
import XCTest
@testable import ShotPromptCore

final class MirrorTests: XCTestCase {
    func testMirrorSetting() {
        XCTAssertEqual(mirrorRepliesKey, "mirrorReplies")
        XCTAssertTrue(mirrorRepliesSetting(nil), "on by default")
        XCTAssertTrue(mirrorRepliesSetting(true))
        XCTAssertFalse(mirrorRepliesSetting(false))
        XCTAssertFalse(mirrorRepliesSetting(NSNumber(value: 0)))
        XCTAssertFalse(mirrorRepliesSetting("NO"), "a launch argument")
        XCTAssertTrue(mirrorRepliesSetting("YES"))
        XCTAssertTrue(mirrorRepliesSetting("abc"))
    }

    func testMirrorsReply() {
        XCTAssertTrue(mirrorsReply(setting: true, shift: false, app: .command))
        XCTAssertFalse(mirrorsReply(setting: true, shift: true, app: .command),
                       "Shift+Enter inverts the setting; also: setting on, Shift+Enter on a follow-up sends and closes")
        XCTAssertTrue(mirrorsReply(setting: false, shift: true, app: .command))
        XCTAssertFalse(mirrorsReply(setting: false, shift: false, app: .command),
                       "also: setting off, plain Enter on a follow-up in a panel Shift+Enter opened sends and closes")
        XCTAssertFalse(mirrorsReply(setting: true, shift: false, app: .claudeCode))
        XCTAssertFalse(mirrorsReply(setting: false, shift: true, app: .clipboard))
        XCTAssertFalse(mirrorsReply(setting: true, shift: false, app: .claudeApp))
    }
    func testThreadLink() {
        let full = "http://127.0.0.1:3773/5f0c1d2e-aaaa-4bbb-8ccc-000000000001/0b7e7c1e-1111-4222-8333-444444444444"
        XCTAssertEqual(threadLink(dispatchOutput: full)?.id, "0b7e7c1e-1111-4222-8333-444444444444")
        XCTAssertEqual(threadLink(dispatchOutput: full)?.url, URL(string: full))
        XCTAssertEqual(threadLink(dispatchOutput: "warning: slow git\nhttp://127.0.0.1:3773/env-1/mcp:0302d64d-b995-4c6b-a548-f745b1d711d9\n")?.id,
                       "mcp:0302d64d-b995-4c6b-a548-f745b1d711d9", "a colon in the id, lines before it, a trailing newline")
        XCTAssertEqual(threadLink(dispatchOutput: "http://127.0.0.1:3773/e/first\nhttp://127.0.0.1:3773/e/second\nlate stderr line")?.id,
                       "second", "the last line that parses wins")
        XCTAssertEqual(threadLink(dispatchOutput: "http://localhost:3773/e/t/")?.id, "t", "the other host, a trailing slash")
        for bad in ["", "ok", "http://127.0.0.1:3773/only-one", "http://127.0.0.1:3773/a/b/c", "ftp://127.0.0.1/a/b",
                    "t3-dispatch: boom", "https://github.com/o/r", "https://t3.example/e/t"] {
            XCTAssertNil(threadLink(dispatchOutput: bad), bad)
        }
        XCTAssertEqual(threadLink(dispatchOutput: "see https://github.com/o/r\nhttp://127.0.0.1:3773/e/t")?.id, "t")
        XCTAssertEqual(threadLink(dispatchOutput: "http://127.0.0.1:3773/e/t\nhttps://github.com/o/r")?.id, "t",
                       "the GitHub line is skipped, not taken")
    }

    func testMirrorStart() {
        let url = "http://127.0.0.1:3773/e/t1"
        XCTAssertNil(mirrorStart(ok: false, output: url, target: .thread(id: "t1"), mirrors: true))
        XCTAssertNil(mirrorStart(ok: true, output: url, target: .thread(id: "t1"), mirrors: false))
        XCTAssertEqual(mirrorStart(ok: true, output: "", target: .thread(id: "t1"), mirrors: true),
                       MirrorStart(threadID: "t1", url: nil), "an open thread's id is known without the URL")
        XCTAssertEqual(mirrorStart(ok: true, output: url, target: .thread(id: "t1"), mirrors: true),
                       MirrorStart(threadID: "t1", url: URL(string: url)))
        XCTAssertEqual(mirrorStart(ok: true, output: "http://127.0.0.1:3773/e/other", target: .thread(id: "t1"), mirrors: true),
                       MirrorStart(threadID: "t1", url: nil), "a link to another thread is dropped")
        XCTAssertEqual(mirrorStart(ok: true, output: "http://127.0.0.1:3773/e/new-id", target: .newThread(root: "/w/a"), mirrors: true),
                       MirrorStart(threadID: "new-id", url: URL(string: "http://127.0.0.1:3773/e/new-id")))
        XCTAssertNil(mirrorStart(ok: true, output: "done", target: .newThread(root: "/w/a"), mirrors: true),
                     "no id: the panel closes as today")
    }
    func testT3Timestamp() {
        XCTAssertEqual(t3Timestamp(parseT3Date("2026-11-30T18:03:23.500Z")!), "2026-11-30T18:03:23.500Z")
        XCTAssertEqual(t3Timestamp(parseT3Date("2026-11-30T18:03:23Z")!), "2026-11-30T18:03:23.000Z")
        XCTAssertEqual(mirrorSince(sendStarted: parseT3Date("2026-11-30T18:03:23.500Z")!), "2026-11-30T18:03:21.500Z")
        XCTAssertEqual(mirrorPollSeconds, 0.3)
        XCTAssertEqual(mirrorSkewSeconds, 2)
        XCTAssertEqual(mirrorMissingSeconds, 20)
    }
}

final class ReplyDBTests: XCTestCase {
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
        "CREATE TABLE orchestration_v2_projection_messages (message_id TEXT PRIMARY KEY, thread_id TEXT, run_id TEXT, role TEXT, created_at TEXT, payload_json TEXT)",
        "CREATE TABLE orchestration_v2_projection_turn_items (turn_item_id TEXT PRIMARY KEY, thread_id TEXT, run_id TEXT, ordinal INTEGER, type TEXT, status TEXT, updated_at TEXT, payload_json TEXT)",
        "CREATE TABLE orchestration_v2_projection_runs (run_id TEXT PRIMARY KEY, thread_id TEXT, status TEXT)",
    ]

    func q(_ s: String?) -> String { s.map { "'\($0.replacingOccurrences(of: "'", with: "''"))'" } ?? "NULL" }

    // `payload` replaces the JSON built from text and createdBy (for bad JSON).
    func message(_ id: String, thread: String = "t", run: String?, role: String = "user", at: String,
                 text: String = "ask", createdBy: String? = nil, payload: String? = nil) -> String {
        let json = payload.map(q) ?? (createdBy.map { "json_object('text', \(q(text)), 'createdBy', \(q($0)))" }
            ?? "json_object('text', \(q(text)))")
        return "INSERT INTO orchestration_v2_projection_messages VALUES (\(q(id)), \(q(thread)), \(q(run)), \(q(role)), \(q(at)), \(json))"
    }

    func item(_ id: String, thread: String = "t", run: String, ordinal: Int, type: String?, status: String?,
              at: String = "2026-11-30T18:00:02.000Z", payload: String = "{}") -> String {
        "INSERT INTO orchestration_v2_projection_turn_items VALUES (\(q(id)), \(q(thread)), \(q(run)), \(ordinal), \(q(type)), \(q(status)), \(q(at)), \(q(payload)))"
    }

    func run(_ id: String, thread: String = "t", status: String) -> String {
        "INSERT INTO orchestration_v2_projection_runs VALUES (\(q(id)), \(q(thread)), \(q(status)))"
    }

    func load(_ path: String, prompt: String = "ask") -> ReplySnapshot? {
        loadReply(databasePath: path, threadID: "t", since: "2026-11-30T18:00:00.000Z", prompt: prompt)
    }

    func items(_ s: ReplySnapshot?) -> [String] { (s?.items ?? []).map { "\($0.type)|\($0.status)|\($0.text)" } }

    func testMissingDatabaseOrTables() throws {
        XCTAssertNil(load(dir.appendingPathComponent("none.sqlite").path))
        XCTAssertNil(load(try makeDB(["CREATE TABLE other (x)"])))
    }

    func testNoAnchor() throws {
        XCTAssertNil(load(try makeDB(schema + [message("u0", run: nil, at: "2026-11-30T17:59:59.000Z")])), "older")
    }

    func testOtherThreadIsNotAnchor() throws {
        XCTAssertNil(load(try makeDB(schema + [message("u0", thread: "other", run: nil, at: "2026-11-30T18:00:01.000Z")])))
    }

    func testAssistantIsNotAnchor() throws {
        XCTAssertNil(load(try makeDB(schema + [message("a0", run: nil, role: "assistant", at: "2026-11-30T18:00:01.000Z")])))
    }

    func testAnchorWithNoRun() throws {
        let path = try makeDB(schema + [message("u1", run: nil, at: "2026-11-30T18:00:01.000Z")])
        XCTAssertEqual(load(path), ReplySnapshot(runStatus: nil, items: []))
    }

    func testFullRun() throws {
        let path = try makeDB(schema + [
            run("r1", status: "running"),
            item("i0", run: "r1", ordinal: 1_000_009, type: "assistant_message", status: "completed",
                 at: "2026-11-30T18:00:05.000Z", payload: #"{"text":"old reply"}"#),
            message("u1", run: "r2", at: "2026-11-30T18:00:01.000Z"),
            run("r2", status: "running"),
            item("i1", run: "r2", ordinal: 2_000_001, type: "user_message", status: "completed", payload: #"{"messageId":"u1"}"#),
            item("i2", run: "r2", ordinal: 2_000_002, type: "command_execution", status: "completed"),
            item("i3", run: "r2", ordinal: 2_000_003, type: "assistant_message", status: "completed", payload: #"{"text":"Hello"}"#),
            item("i4", run: "r2", ordinal: 2_000_004, type: "dynamic_tool", status: "running"),
            item("i5", run: "r2", ordinal: 2_000_005, type: "error", status: "failed", payload: #"{"failure":{"message":"boom"}}"#),
            item("i6", run: "r2", ordinal: 2_000_006, type: "user_input_request", status: "waiting"),
        ])
        let s = load(path)
        XCTAssertEqual(s?.runStatus, "running")
        XCTAssertEqual(items(s), ["command_execution|completed|", "assistant_message|completed|Hello",
                                  "dynamic_tool|running|", "error|failed|boom", "user_input_request|waiting|"])
    }

    func testSteerTakesItemsAfterTheMessage() throws {
        let path = try makeDB(schema + [
            run("r1", status: "running"),
            message("u1", run: "r1", at: "2026-11-30T18:00:01.000Z"),
            item("i1", run: "r1", ordinal: 1_000_003, type: "assistant_message", status: "completed", payload: #"{"text":"before"}"#),
            item("i2", run: "r1", ordinal: 1_000_007, type: "user_message", status: "completed", payload: #"{"messageId":"u1"}"#),
            item("i3", run: "r1", ordinal: 1_000_008, type: "assistant_message", status: "completed", payload: #"{"text":"after"}"#),
        ])
        XCTAssertEqual(items(load(path)), ["assistant_message|completed|after"])
    }

    func testRunFromMessageRowWithoutTurnItem() throws {
        let path = try makeDB(schema + [
            message("u1", run: "r2", at: "2026-11-30T18:00:01.000Z"),
            run("r2", status: "running"),
            item("i1", run: "r2", ordinal: 2_000_001, type: "command_execution", status: "running"),
            item("i2", run: "r2", ordinal: 2_000_002, type: "assistant_message", status: "completed", payload: #"{"text":"A"}"#),
        ])
        XCTAssertEqual(items(load(path)), ["command_execution|running|", "assistant_message|completed|A"])
    }

    func testMissingRunRow() throws {
        let path = try makeDB(schema + [
            message("u1", run: "r2", at: "2026-11-30T18:00:01.000Z"),
            item("i1", run: "r2", ordinal: 2_000_002, type: "assistant_message", status: "completed", payload: #"{"text":"A"}"#),
        ])
        XCTAssertEqual(load(path), ReplySnapshot(runStatus: nil, items: [ReplyItem(type: "assistant_message", status: "completed", text: "A")]))
    }

    func testPromptTextBreaksATie() throws {
        let path = try makeDB(schema + [
            message("u-other", run: "r2", at: "2026-11-30T18:00:01.000Z", text: "other"),
            message("u-mine", run: "r3", at: "2026-11-30T18:00:02.000Z", text: "ask"),
            run("r2", status: "completed"), run("r3", status: "running"),
        ])
        XCTAssertEqual(load(path)?.runStatus, "running", "the message with the prompt's text")
        XCTAssertEqual(load(path, prompt: "no such text")?.runStatus, "completed", "else the earliest")
    }

    func testAgentRowsAreNeverTheAnchor() throws {
        let path = try makeDB(schema + [
            message("u-agent", run: "r2", at: "2026-11-30T18:00:01.000Z", text: "notice", createdBy: "agent"),
            message("u-mine", run: "r3", at: "2026-11-30T18:00:02.000Z", text: "ask", createdBy: "user"),
            run("r2", status: "completed"), run("r3", status: "running"),
        ])
        XCTAssertEqual(load(path, prompt: "no such text")?.runStatus, "running")
    }

    func testOnlyAnAgentRow() throws {
        let path = try makeDB(schema + [
            message("u-agent", run: "r2", at: "2026-11-30T18:00:01.000Z", text: "notice", createdBy: "agent"),
            run("r2", status: "completed"),
        ])
        XCTAssertNil(load(path))
    }

    func testBadJSON() throws {
        let path = try makeDB(schema + [
            message("u1", run: "r2", at: "2026-11-30T18:00:01.000Z", payload: "not json"),
            run("r2", status: "running"),
            item("i1", run: "r2", ordinal: 2_000_001, type: "assistant_message", status: "completed", payload: "not json"),
            item("i2", run: "r2", ordinal: 2_000_002, type: "error", status: "failed", payload: "not json"),
            item("i3", run: "r2", ordinal: 2_000_003, type: nil, status: nil),
        ])
        XCTAssertEqual(items(load(path)), ["assistant_message|completed|", "error|failed|", "||"])
    }

    func testOpensReadOnly() throws {
        let path = try makeDB(schema + [message("u1", run: nil, at: "2026-11-30T18:00:01.000Z")])
        _ = load(path)
        // The file is untouched: no journal or WAL left behind by a writer.
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + "-wal"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + "-journal"))
    }
}

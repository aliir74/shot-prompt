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
        XCTAssertFalse(
            mirrorsReply(setting: true, shift: true, app: .command),
            "Shift+Enter inverts the setting; also: setting on, Shift+Enter on a follow-up sends and closes")
        XCTAssertTrue(mirrorsReply(setting: false, shift: true, app: .command))
        XCTAssertFalse(
            mirrorsReply(setting: false, shift: false, app: .command),
            "also: setting off, plain Enter on a follow-up in a panel Shift+Enter opened sends and closes")
        XCTAssertFalse(mirrorsReply(setting: true, shift: false, app: .claudeCode))
        XCTAssertFalse(mirrorsReply(setting: false, shift: true, app: .clipboard))
        XCTAssertFalse(mirrorsReply(setting: true, shift: false, app: .claudeApp))
    }
    func testThreadLink() {
        let full = "http://127.0.0.1:3773/5f0c1d2e-aaaa-4bbb-8ccc-000000000001/0b7e7c1e-1111-4222-8333-444444444444"
        XCTAssertEqual(threadLink(dispatchOutput: full)?.id, "0b7e7c1e-1111-4222-8333-444444444444")
        XCTAssertEqual(threadLink(dispatchOutput: full)?.url, URL(string: full))
        XCTAssertEqual(
            threadLink(
                dispatchOutput:
                    "warning: slow git\nhttp://127.0.0.1:3773/env-1/mcp:0302d64d-b995-4c6b-a548-f745b1d711d9\n")?.id,
            "mcp:0302d64d-b995-4c6b-a548-f745b1d711d9", "a colon in the id, lines before it, a trailing newline")
        XCTAssertEqual(
            threadLink(
                dispatchOutput: "http://127.0.0.1:3773/e/first\nhttp://127.0.0.1:3773/e/second\nlate stderr line")?.id,
            "second", "the last line that parses wins")
        XCTAssertEqual(
            threadLink(dispatchOutput: "http://localhost:3773/e/t/")?.id, "t", "the other host, a trailing slash")
        for bad in [
            "", "ok", "http://127.0.0.1:3773/only-one", "http://127.0.0.1:3773/a/b/c", "ftp://127.0.0.1/a/b",
            "t3-dispatch: boom", "https://github.com/o/r", "https://t3.example/e/t", "http:e/t",
        ] {
            XCTAssertNil(threadLink(dispatchOutput: bad), bad)
        }
        XCTAssertEqual(threadLink(dispatchOutput: "see https://github.com/o/r\nhttp://127.0.0.1:3773/e/t")?.id, "t")
        XCTAssertEqual(
            threadLink(dispatchOutput: "http://127.0.0.1:3773/e/t\nhttps://github.com/o/r")?.id, "t",
            "the GitHub line is skipped, not taken")
    }

    func testMirrorStart() {
        let url = "http://127.0.0.1:3773/e/t1"
        XCTAssertNil(mirrorStart(ok: false, output: url, target: .thread(id: "t1"), mirrors: true))
        XCTAssertNil(mirrorStart(ok: true, output: url, target: .thread(id: "t1"), mirrors: false))
        XCTAssertEqual(
            mirrorStart(ok: true, output: "", target: .thread(id: "t1"), mirrors: true),
            MirrorStart(threadID: "t1", url: nil), "an open thread's id is known without the URL")
        XCTAssertEqual(
            mirrorStart(ok: true, output: url, target: .thread(id: "t1"), mirrors: true),
            MirrorStart(threadID: "t1", url: URL(string: url)))
        XCTAssertEqual(
            mirrorStart(ok: true, output: "http://127.0.0.1:3773/e/other", target: .thread(id: "t1"), mirrors: true),
            MirrorStart(threadID: "t1", url: nil), "a link to another thread is dropped")
        XCTAssertEqual(
            mirrorStart(
                ok: true, output: "http://127.0.0.1:3773/e/new-id", target: .newThread(root: "/w/a"), mirrors: true),
            MirrorStart(threadID: "new-id", url: URL(string: "http://127.0.0.1:3773/e/new-id")))
        XCTAssertNil(
            mirrorStart(ok: true, output: "done", target: .newThread(root: "/w/a"), mirrors: true),
            "no id: the panel closes as today")
    }
    func testT3Timestamp() {
        XCTAssertEqual(t3Timestamp(parseT3Date("2026-11-30T18:03:23.500Z")!), "2026-11-30T18:03:23.500Z")
        XCTAssertEqual(t3Timestamp(parseT3Date("2026-11-30T18:03:23Z")!), "2026-11-30T18:03:23.000Z")
        XCTAssertEqual(mirrorSince(sendStarted: parseT3Date("2026-11-30T18:03:23.500Z")!), "2026-11-30T18:03:21.500Z")
        XCTAssertEqual(mirrorPollSeconds, 0.1)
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
    func message(
        _ id: String, thread: String = "t", run: String?, role: String = "user", at: String,
        text: String = "ask", createdBy: String? = nil, payload: String? = nil
    ) -> String {
        let json =
            payload.map(q)
            ?? (createdBy.map { "json_object('text', \(q(text)), 'createdBy', \(q($0)))" }
                ?? "json_object('text', \(q(text)))")
        return
            "INSERT INTO orchestration_v2_projection_messages VALUES (\(q(id)), \(q(thread)), \(q(run)), \(q(role)), \(q(at)), \(json))"
    }

    func item(
        _ id: String, thread: String = "t", run: String, ordinal: Int, type: String?, status: String?,
        at: String = "2026-11-30T18:00:02.000Z", payload: String = "{}"
    ) -> String {
        "INSERT INTO orchestration_v2_projection_turn_items VALUES (\(q(id)), \(q(thread)), \(q(run)), \(ordinal), \(q(type)), \(q(status)), \(q(at)), \(q(payload)))"
    }

    func run(_ id: String, thread: String = "t", status: String) -> String {
        "INSERT INTO orchestration_v2_projection_runs VALUES (\(q(id)), \(q(thread)), \(q(status)))"
    }

    func load(_ path: String, prompt: String = "ask", after: ReplyAnchor? = nil) -> ReplySnapshot? {
        loadReply(databasePath: path, threadID: "t", since: "2026-11-30T18:00:00.000Z", prompt: prompt, after: after)
    }

    func items(_ s: ReplySnapshot?) -> [String] { (s?.items ?? []).map { "\($0.type)|\($0.status)|\($0.text)" } }

    func testMissingDatabaseOrTables() throws {
        XCTAssertNil(load(dir.appendingPathComponent("none.sqlite").path))
        XCTAssertNil(load(try makeDB(["CREATE TABLE other (x)"])))
    }

    func testMissingRunsTable() throws {
        let path = try makeDB(Array(schema.prefix(2)) + [message("u1", run: "r2", at: "2026-11-30T18:00:01.000Z")])
        XCTAssertNil(load(path), "the run's status cannot be read")
    }

    func testNoAnchor() throws {
        XCTAssertNil(load(try makeDB(schema + [message("u0", run: nil, at: "2026-11-30T17:59:59.000Z")])), "older")
    }

    func testOtherThreadIsNotAnchor() throws {
        XCTAssertNil(
            load(try makeDB(schema + [message("u0", thread: "other", run: nil, at: "2026-11-30T18:00:01.000Z")])))
    }

    func testAssistantIsNotAnchor() throws {
        XCTAssertNil(
            load(try makeDB(schema + [message("a0", run: nil, role: "assistant", at: "2026-11-30T18:00:01.000Z")])))
    }

    func testAnchorWithNoRun() throws {
        let path = try makeDB(schema + [message("u1", run: nil, at: "2026-11-30T18:00:01.000Z")])
        XCTAssertEqual(
            load(path),
            ReplySnapshot(
                runStatus: nil, items: [],
                anchor: ReplyAnchor(id: "u1", at: "2026-11-30T18:00:01.000Z")))
    }

    func testFullRun() throws {
        let path = try makeDB(
            schema + [
                run("r1", status: "running"),
                item(
                    "i0", run: "r1", ordinal: 1_000_009, type: "assistant_message", status: "completed",
                    at: "2026-11-30T18:00:05.000Z", payload: #"{"text":"old reply"}"#),
                message("u1", run: "r2", at: "2026-11-30T18:00:01.000Z"),
                run("r2", status: "running"),
                item(
                    "i1", run: "r2", ordinal: 2_000_001, type: "user_message", status: "completed",
                    payload: #"{"messageId":"u1"}"#),
                item("i2", run: "r2", ordinal: 2_000_002, type: "command_execution", status: "completed"),
                item(
                    "i3", run: "r2", ordinal: 2_000_003, type: "assistant_message", status: "completed",
                    payload: #"{"text":"Hello"}"#),
                item("i4", run: "r2", ordinal: 2_000_004, type: "dynamic_tool", status: "running"),
                item(
                    "i5", run: "r2", ordinal: 2_000_005, type: "error", status: "failed",
                    payload: #"{"failure":{"message":"boom"}}"#),
                item("i6", run: "r2", ordinal: 2_000_006, type: "user_input_request", status: "waiting"),
            ])
        let s = load(path)
        XCTAssertEqual(s?.runStatus, "running")
        XCTAssertEqual(
            items(s),
            [
                "command_execution|completed|", "assistant_message|completed|Hello",
                "dynamic_tool|running|", "error|failed|boom", "user_input_request|waiting|",
            ])
    }

    func testToolLabelsFromTheDatabase() throws {
        let path = try makeDB(
            schema + [
                message("u1", run: "r2", at: "2026-11-30T18:00:01.000Z"),
                run("r2", status: "running"),
                item(
                    "i1", run: "r2", ordinal: 7, type: "command_execution", status: "completed",
                    payload: #"{"input":"git status"}"#),
                item(
                    "i2", run: "r2", ordinal: 8, type: "command_execution", status: "completed",
                    payload: #"{"input":{"cmd":"x"}}"#),
                item(
                    "i3", run: "r2", ordinal: 9, type: "file_change", status: "completed",
                    payload: #"{"fileName":"/a/b/main.swift"}"#),
                item(
                    "i4", run: "r2", ordinal: 10, type: "dynamic_tool", status: "running",
                    payload: #"{"title":"Read /a/Mirror.swift","toolName":"Read"}"#),
                item(
                    "i5", run: "r2", ordinal: 11, type: "dynamic_tool", status: "running",
                    payload: #"{"title":"","toolName":"html_render"}"#),
                item(
                    "i6", run: "r2", ordinal: 12, type: "file_search", status: "running",
                    payload: #"{"pattern":"replyScroll"}"#),
                item(
                    "i7", run: "r2", ordinal: 13, type: "reasoning", status: "running", payload: #"{"title":"secret"}"#),
                item(
                    "i8", run: "r2", ordinal: 14, type: "command_execution", status: "running",
                    payload: "{\"input\":\"\(String(repeating: "a", count: 500))\"}"),
            ])
        let s = load(path)
        XCTAssertEqual(
            items(s).prefix(7),
            [
                "command_execution|completed|git status", "command_execution|completed|",
                "file_change|completed|/a/b/main.swift", "dynamic_tool|running|Read /a/Mirror.swift",
                "dynamic_tool|running|html_render", "file_search|running|Search replyScroll",
                "reasoning|running|",
            ])
        XCTAssertEqual(s?.items.last?.text.count, 300, "never a whole payload")
        XCTAssertEqual(s?.items.map(\.ordinal), Array(7...14))
    }

    func testOrdinalThatIsNotANumber() throws {
        let path = try makeDB(
            schema + [
                message("u1", run: "r2", at: "2026-11-30T18:00:01.000Z"),
                run("r2", status: "running"),
                "INSERT INTO orchestration_v2_projection_turn_items VALUES ('i1', 't', 'r2', 'x', 'command_execution', 'running', '2026-11-30T18:00:02.000Z', '{\"input\":\"ls\"}')",
            ])
        XCTAssertEqual(load(path)?.items.map(\.ordinal), [0])
    }

    func testWorkspacePreparationIsNotATool() throws {
        let path = try makeDB(
            schema + [
                message("u1", run: "r2", at: "2026-11-30T18:00:01.000Z"),
                run("r2", status: "completed"),
                item(
                    "i1", run: "r2", ordinal: 2_000_002, type: "command_execution", status: "completed",
                    payload: #"{"id":"turn-item:provider:claudeAgent:native-item:workspace-preparation%3Arun"}"#),
                item(
                    "i2", run: "r2", ordinal: 2_000_003, type: "command_execution", status: "completed",
                    payload: #"{"id":"turn-item:provider:claudeAgent:native-item:toolu_1"}"#),
                item(
                    "i3", run: "r2", ordinal: 2_000_004, type: "assistant_message", status: "completed",
                    payload: #"{"text":"A"}"#),
            ])
        XCTAssertEqual(items(load(path)), ["command_execution|completed|", "assistant_message|completed|A"])
    }

    func testSteerTakesItemsAfterTheMessage() throws {
        let path = try makeDB(
            schema + [
                run("r1", status: "running"),
                message("u1", run: "r1", at: "2026-11-30T18:00:01.000Z"),
                item(
                    "i1", run: "r1", ordinal: 1_000_003, type: "assistant_message", status: "completed",
                    payload: #"{"text":"before"}"#),
                item(
                    "i2", run: "r1", ordinal: 1_000_007, type: "user_message", status: "completed",
                    payload: #"{"messageId":"u1"}"#),
                item(
                    "i3", run: "r1", ordinal: 1_000_008, type: "assistant_message", status: "completed",
                    payload: #"{"text":"after"}"#),
            ])
        XCTAssertEqual(items(load(path)), ["assistant_message|completed|after"])
    }

    func testRunFromMessageRowWithoutTurnItem() throws {
        let path = try makeDB(
            schema + [
                message("u1", run: "r2", at: "2026-11-30T18:00:01.000Z"),
                run("r2", status: "running"),
                item("i1", run: "r2", ordinal: 2_000_001, type: "command_execution", status: "running"),
                item(
                    "i2", run: "r2", ordinal: 2_000_002, type: "assistant_message", status: "completed",
                    payload: #"{"text":"A"}"#),
            ])
        XCTAssertEqual(items(load(path)), ["command_execution|running|", "assistant_message|completed|A"])
    }

    func testMissingRunRow() throws {
        let path = try makeDB(
            schema + [
                message("u1", run: "r2", at: "2026-11-30T18:00:01.000Z"),
                item(
                    "i1", run: "r2", ordinal: 2_000_002, type: "assistant_message", status: "completed",
                    payload: #"{"text":"A"}"#),
            ])
        XCTAssertEqual(
            load(path),
            ReplySnapshot(
                runStatus: nil,
                items: [ReplyItem(type: "assistant_message", status: "completed", text: "A", ordinal: 2_000_002)],
                anchor: ReplyAnchor(id: "u1", at: "2026-11-30T18:00:01.000Z")))
    }

    func testPromptTextBreaksATie() throws {
        let path = try makeDB(
            schema + [
                message("u-other", run: "r2", at: "2026-11-30T18:00:01.000Z", text: "other"),
                message("u-mine", run: "r3", at: "2026-11-30T18:00:02.000Z", text: "ask"),
                run("r2", status: "completed"), run("r3", status: "running"),
            ])
        XCTAssertEqual(load(path)?.runStatus, "running", "the message with the prompt's text")
        XCTAssertEqual(load(path, prompt: "no such text")?.runStatus, "completed", "else the earliest")
    }

    func testSameTextFollowUpsInsideTheSkew() throws {
        // Two "yes" follow-ups a second apart: both are after the second send's `since`.
        let path = try makeDB(
            schema + [
                message("u1", run: "r1", at: "2026-11-30T18:00:01.000Z", text: "yes"),
                message("u2", run: "r2", at: "2026-11-30T18:00:02.000Z", text: "yes"),
                message("u3", run: "r3", at: "2026-11-30T18:00:03.000Z", text: "yes"),
                run("r1", status: "completed"), run("r2", status: "running"), run("r3", status: "queued"),
            ])
        let first = load(path, prompt: "yes")
        XCTAssertEqual(first?.anchor, ReplyAnchor(id: "u1", at: "2026-11-30T18:00:01.000Z"))
        let second = load(path, prompt: "yes", after: first?.anchor)
        XCTAssertEqual(second?.runStatus, "running", "not the earlier turn's message")
        XCTAssertEqual(load(path, prompt: "yes", after: second?.anchor)?.runStatus, "queued", "nor one before it")
        XCTAssertNil(load(path, prompt: "yes", after: ReplyAnchor(id: "u3", at: "2026-11-30T18:00:03.000Z")))
    }

    func testFailedStepIsNoSnapshot() throws {
        // A read that fails part-way (here a run status that overflows) is no
        // snapshot, never a shorter one.
        let path = try makeDB(
            Array(schema.prefix(2)) + [
                "CREATE TABLE big (n INTEGER)", "INSERT INTO big VALUES (-9223372036854775808)",
                "CREATE VIEW orchestration_v2_projection_runs AS SELECT 'r2' AS run_id, 't' AS thread_id, abs(n) AS status FROM big",
                message("u1", run: "r2", at: "2026-11-30T18:00:01.000Z"),
            ])
        XCTAssertNil(load(path))
    }

    func testAgentRowsAreNeverTheAnchor() throws {
        let path = try makeDB(
            schema + [
                message("u-agent", run: "r2", at: "2026-11-30T18:00:01.000Z", text: "notice", createdBy: "agent"),
                message("u-mine", run: "r3", at: "2026-11-30T18:00:02.000Z", text: "ask", createdBy: "user"),
                run("r2", status: "completed"), run("r3", status: "running"),
            ])
        XCTAssertEqual(load(path, prompt: "no such text")?.runStatus, "running")
    }

    func testOnlyAnAgentRow() throws {
        let path = try makeDB(
            schema + [
                message("u-agent", run: "r2", at: "2026-11-30T18:00:01.000Z", text: "notice", createdBy: "agent"),
                run("r2", status: "completed"),
            ])
        XCTAssertNil(load(path))
    }

    func testBadJSON() throws {
        let path = try makeDB(
            schema + [
                message("u1", run: "r2", at: "2026-11-30T18:00:01.000Z", payload: "not json"),
                run("r2", status: "running"),
                item(
                    "i1", run: "r2", ordinal: 2_000_001, type: "assistant_message", status: "completed",
                    payload: "not json"),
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

final class ReplyViewMirrorTests: XCTestCase {
    func testToolLabel() {
        XCTAssertEqual(toolLabel(type: "command_execution", text: "git   status\nsecond line"), "$ git status")
        XCTAssertEqual(toolLabel(type: "command_execution", text: ""), "Command")
        XCTAssertEqual(toolLabel(type: "command_execution", text: "  \nls -la"), "$ ls -la", "the first line with text")
        XCTAssertEqual(toolLabel(type: "command_execution", text: " \n  "), "Command")
        XCTAssertEqual(toolLabel(type: "file_change", text: "   "), "Edit")
        XCTAssertEqual(toolLabel(type: "file_change", text: "/Users/a/Sources/main.swift"), "Edit main.swift")
        XCTAssertEqual(toolLabel(type: "file_change", text: ""), "Edit")
        XCTAssertEqual(toolLabel(type: "dynamic_tool", text: "Read /Users/a/Mirror.swift"), "Read Mirror.swift")
        XCTAssertEqual(toolLabel(type: "dynamic_tool", text: "Read ~/x/notes.md"), "Read notes.md")
        XCTAssertEqual(toolLabel(type: "dynamic_tool", text: "Skill: code-review"), "Skill: code-review")
        XCTAssertEqual(toolLabel(type: "dynamic_tool", text: "/"), "/", "a bare slash is not a path")
        XCTAssertEqual(
            toolLabel(type: "dynamic_tool", text: "Read //"), "Read //", "only slashes: no file name to cut to")
        XCTAssertEqual(toolLabel(type: "dynamic_tool", text: ""), "Tool")
        XCTAssertEqual(toolLabel(type: "subagent", text: "Fix review findings"), "Agent: Fix review findings")
        XCTAssertEqual(toolLabel(type: "subagent", text: ""), "Agent")
        XCTAssertEqual(toolLabel(type: "web_search", text: ""), "Web search")
        XCTAssertEqual(toolLabel(type: "file_search", text: ""), "Search")
        let long = toolLabel(type: "command_execution", text: String(repeating: "a", count: 300))
        XCTAssertEqual(long.count, toolLabelChars)
        XCTAssertTrue(long.hasSuffix("…"))
    }

    func testToolLines() {
        let item = { (type: String, status: String, text: String, n: Int) in
            ReplyItem(type: type, status: status, text: text, ordinal: n)
        }
        XCTAssertEqual(toolLines([]), [])
        XCTAssertEqual(
            toolLines([
                item("command_execution", "completed", "ls", 1), item("file_change", "failed", "/a/b.swift", 2),
                item("reasoning", "running", "", 3), item("dynamic_tool", "running", "Read /a/c.swift", 4),
            ]),
            [
                ToolLine(id: 1, label: "$ ls", state: .done), ToolLine(id: 2, label: "Edit b.swift", state: .failed),
                ToolLine(id: 4, label: "Read c.swift", state: .running),
            ])
        XCTAssertEqual(
            toolLines([
                item("command_execution", "completed", "ls", 1), item("assistant_message", "completed", "Hi", 2),
                item("command_execution", "cancelled", "pwd", 3),
            ]),
            [ToolLine(id: 3, label: "$ pwd", state: .failed)], "only tools since the last text")
        XCTAssertEqual(
            toolLines([
                item("command_execution", "completed", "ls", 1), item("assistant_message", "completed", "Hi", 2),
            ]), [])
        let many = (1...9).map { item("command_execution", "completed", "c\($0)", $0) }
        XCTAssertEqual(toolLines(many).map(\.id), Array(6...9), "the last \(tickerLineCount)")
    }

    func testTickerInTheView() {
        let s = ReplySnapshot(
            runStatus: "running",
            items: [ReplyItem(type: "command_execution", status: "running", text: "ls", ordinal: 5)])
        XCTAssertEqual(
            replyView(s, waited: 0, toThread: false).tools, [ToolLine(id: 5, label: "$ ls", state: .running)])
        let done = ReplySnapshot(runStatus: "completed", items: s.items)
        XCTAssertEqual(replyView(done, waited: 0, toThread: false).tools, [], "no ticker once the run settles")
    }

    func testBusy() {
        for phase in [ReplyPhase.sending, .queued, .working] {
            XCTAssertTrue(ReplyView(phase: phase, markdown: "", status: "", polling: true, offersOpen: false).busy)
        }
        for phase in [ReplyPhase.waiting, .done, .stopped] {
            XCTAssertFalse(ReplyView(phase: phase, markdown: "", status: "", polling: true, offersOpen: false).busy)
        }
    }

    let tool = ("command_execution", "completed", "")

    func snap(_ status: String?, _ items: (String, String, String)...) -> ReplySnapshot {
        ReplySnapshot(runStatus: status, items: items.map { ReplyItem(type: $0.0, status: $0.1, text: $0.2) })
    }

    func view(_ s: ReplySnapshot?, waited: TimeInterval = 0, toThread: Bool = false) -> ReplyView {
        replyView(s, waited: waited, toThread: toThread)
    }

    func testNoSnapshot() {
        XCTAssertEqual(
            view(nil),
            ReplyView(phase: .sending, markdown: "", status: "waiting for T3…", polling: true, offersOpen: false))
        XCTAssertEqual(
            view(nil, waited: 20),
            ReplyView(
                phase: .sending, markdown: "", status: "T3 has not shown this message yet", polling: true,
                offersOpen: true))
        XCTAssertEqual(
            view(nil, toThread: true),
            ReplyView(phase: .queued, markdown: "", status: "queued in T3…", polling: true, offersOpen: false),
            "an open thread may be busy")
        XCTAssertEqual(
            view(nil, waited: 20, toThread: true),
            ReplyView(phase: .queued, markdown: "", status: "queued in T3…", polling: true, offersOpen: true))
    }

    func testNoRunYet() {
        let waiting = ReplyView(
            phase: .sending, markdown: "", status: "waiting for T3…", polling: true, offersOpen: false)
        XCTAssertEqual(view(snap(nil)), waiting)
        XCTAssertEqual(view(snap(nil), waited: 60), waiting)
        XCTAssertEqual(
            view(snap(nil), toThread: true),
            ReplyView(phase: .queued, markdown: "", status: "queued in T3…", polling: true, offersOpen: false))
        XCTAssertEqual(
            view(snap(nil), waited: 20, toThread: true).offersOpen, true,
            "a send into an open thread keeps queued and offers the link after 20 s")
        for toThread in [false, true] {
            XCTAssertEqual(
                view(snap("queued"), toThread: toThread),
                ReplyView(phase: .queued, markdown: "", status: "queued in T3…", polling: true, offersOpen: false))
        }
    }

    func testWorking() {
        XCTAssertEqual(
            view(snap("running")),
            ReplyView(phase: .working, markdown: "", status: "thinking…", polling: true, offersOpen: false))
        for s in ["preparing", "starting", "brand_new", ""] { XCTAssertEqual(view(snap(s)).phase, .working, s) }
        XCTAssertEqual(view(snap("running", tool, ("dynamic_tool", "running", ""))).status, "running 2 tools…")
        let v = view(snap("running", tool, ("assistant_message", "completed", "A"), ("web_search", "running", "")))
        XCTAssertEqual(v.markdown, "A")
        XCTAssertEqual(v.status, "running 1 tool…", "tools since the last text")
        let t = view(
            snap(
                "running", ("assistant_message", "completed", "A"), ("reasoning", "running", ""),
                ("assistant_message", "completed", "B"), ("assistant_message", "completed", "  \n")))
        XCTAssertEqual(t.markdown, "A\n\nB")
        XCTAssertEqual(t.status, "thinking…")
    }

    func testWhatCountsAsATool() {
        for type in ["file_change", "file_search", "subagent"] {
            XCTAssertEqual(view(snap("running", (type, "running", ""))).status, "running 1 tool…", type)
        }
        for type in ["checkpoint", "notification"] {
            XCTAssertEqual(view(snap("running", (type, "running", ""))).status, "thinking…", type)
        }
    }

    func testWaitingOnYou() {
        XCTAssertEqual(
            view(snap("running", ("assistant_message", "completed", "A"), ("user_input_request", "waiting", ""))),
            ReplyView(phase: .waiting, markdown: "A", status: "T3 is waiting for you", polling: true, offersOpen: true))
        for (type, status) in [
            ("approval_request", "pending"), ("secret_request", "running"), ("link_request", "waiting"),
        ] {
            XCTAssertEqual(
                view(snap("running", ("assistant_message", "completed", "A"), (type, status, ""))).phase, .waiting, type
            )
        }
        // A request left open under a settled run (seen in the real database) is stale.
        XCTAssertEqual(
            view(snap("completed", ("assistant_message", "completed", "A"), ("user_input_request", "waiting", ""))),
            ReplyView(phase: .done, markdown: "A", status: "done", polling: false, offersOpen: false))
        XCTAssertEqual(view(snap("cancelled", ("approval_request", "pending", ""))).phase, .stopped)
        XCTAssertEqual(view(snap("waiting")).phase, .waiting)
        XCTAssertEqual(view(snap("running", ("approval_request", "completed", ""))).phase, .working)
    }

    func testDone() {
        XCTAssertEqual(
            view(snap("completed", tool, tool, ("assistant_message", "completed", "Done."))),
            ReplyView(phase: .done, markdown: "Done.", status: "done · 2 tools", polling: false, offersOpen: false))
        XCTAssertEqual(view(snap("completed", ("assistant_message", "completed", "Hi"))).status, "done")
        XCTAssertEqual(
            view(snap("completed", tool)),
            ReplyView(phase: .done, markdown: "", status: "done · 1 tool", polling: false, offersOpen: true))
    }

    func testStopped() {
        XCTAssertEqual(
            view(snap("failed", ("error", "failed", "Usage limit reached"))),
            ReplyView(
                phase: .stopped, markdown: "", status: "T3 failed: Usage limit reached", polling: false,
                offersOpen: true))
        XCTAssertEqual(view(snap("failed")).status, "T3 failed")
        let long = String(repeating: "x", count: 200)
        let cut = view(snap("failed", ("error", "failed", long))).status
        XCTAssertEqual(cut, "T3 failed: " + String(repeating: "x", count: 119) + "…")
        for s in ["cancelled", "interrupted", "rolled_back"] {
            XCTAssertEqual(
                view(snap(s)),
                ReplyView(phase: .stopped, markdown: "", status: "stopped in T3", polling: false, offersOpen: true), s)
        }
    }

    func testReplyChrome() {
        let waiting = view(
            snap("running", ("assistant_message", "completed", "A"), ("user_input_request", "waiting", "")))
        XCTAssertEqual(
            replyChrome(view: waiting, hasURL: true),
            ReplyChrome(showsOpen: true, showsCopy: true, showsSettle: false, tone: .attention))
        XCTAssertEqual(
            replyChrome(view: waiting, hasURL: false),
            ReplyChrome(showsOpen: false, showsCopy: true, showsSettle: false, tone: .attention))
        let done = view(snap("completed", ("assistant_message", "completed", "A")))
        // A finished reply keeps a way to the whole thread.
        XCTAssertEqual(
            replyChrome(view: done, hasURL: true),
            ReplyChrome(showsOpen: true, showsCopy: true, showsSettle: true, tone: .normal))
        XCTAssertFalse(replyChrome(view: done, hasURL: false).showsOpen)
        // A follow-up on its way: the run on screen is no longer the thread's last.
        XCTAssertFalse(replyChrome(view: done, hasURL: true, sending: true).showsSettle)
        let toolsOnly = view(snap("completed", tool))
        XCTAssertEqual(
            replyChrome(view: toolsOnly, hasURL: true),
            ReplyChrome(showsOpen: true, showsCopy: false, showsSettle: true, tone: .normal))
        let failed = view(snap("failed", ("error", "failed", "boom")))
        XCTAssertEqual(
            replyChrome(view: failed, hasURL: true),
            ReplyChrome(showsOpen: true, showsCopy: false, showsSettle: false, tone: .error))
        XCTAssertEqual(
            replyChrome(view: view(snap("running")), hasURL: true),
            ReplyChrome(showsOpen: false, showsCopy: false, showsSettle: false, tone: .normal))
    }

    func testSettleFailure() {
        XCTAssertEqual(settleFailure(""), "could not settle")
        XCTAssertEqual(
            settleFailure("noise\nt3-dispatch: T3 refused it"), "could not settle: t3-dispatch: T3 refused it")
        let refused =
            #"t3-dispatch: T3 refused the settle for thread t: [{"_tag": "Fail", "error": {"message": "Thread t is still running. Stop it before settling.", "detail": "x"}}]"#
        XCTAssertEqual(settleFailure(refused), "could not settle: Thread t is still running. Stop it before settling.")
        XCTAssertEqual(
            settleFailure(String(repeating: "x", count: 200)),
            "could not settle: " + String(repeating: "x", count: 119) + "…")
    }

    func testFollowupPayload() {
        let context = CaptureContext(appName: "Chrome")
        let a = URL(fileURLWithPath: "/a.png")
        let w = URL(fileURLWithPath: "/w.png")
        let b = URL(fileURLWithPath: "/b.png")
        let first = followupPayload(typed: "why?", context: context, images: [a, w], extra: [b], mirroring: false)
        XCTAssertEqual(first.prompt, promptWithContext("why?", context, captures: 2))
        XCTAssertEqual(first.images, [a, w, b])
        let followup = followupPayload(typed: "why?", context: context, images: [a, w], extra: [b], mirroring: true)
        XCTAssertEqual(followup.prompt, "why?", "the capture context went with the first message")
        XCTAssertEqual(followup.images, [b])
        XCTAssertEqual(
            followupPayload(typed: "why?", context: context, images: [a, w], extra: [], mirroring: true).images, [])
    }

    func testStatusHeld() {
        XCTAssertFalse(statusHeld(sending: false, noted: false, actedSinceNote: false))
        XCTAssertTrue(statusHeld(sending: true, noted: false, actedSinceNote: false), "a follow-up is being sent")
        XCTAssertTrue(
            statusHeld(sending: false, noted: true, actedSinceNote: false), "its failure or the capture limit shows")
        XCTAssertFalse(statusHeld(sending: false, noted: true, actedSinceNote: true))
        XCTAssertTrue(statusHeld(sending: true, noted: true, actedSinceNote: true))
    }

    func testPolling() {
        let t0 = Date(timeIntervalSince1970: 1000)
        let working = view(snap("running"))
        let done = view(snap("completed", ("assistant_message", "completed", "A")))
        let done2 = view(
            snap("completed", ("assistant_message", "completed", "A"), ("assistant_message", "completed", "B")))
        func poll(_ s: ReplySnapshot?, last: ReplyView?, steady: Date?, at: TimeInterval) -> MirrorPoll {
            mirrorPoll(s, last: last, steadySince: steady, waited: 5, toThread: false, now: t0 + at)
        }
        XCTAssertEqual(
            poll(snap("running"), last: nil, steady: nil, at: 0),
            MirrorPoll(view: working, steadySince: nil, again: true))
        // The first settled view starts the clock, and the same view keeps it.
        let a = poll(snap("completed", ("assistant_message", "completed", "A")), last: working, steady: nil, at: 0)
        XCTAssertEqual(a, MirrorPoll(view: done, steadySince: t0, again: true))
        XCTAssertEqual(
            poll(snap("completed", ("assistant_message", "completed", "A")), last: done, steady: t0, at: 0.3),
            MirrorPoll(view: done, steadySince: t0, again: true), "T3 may still write rows")
        // A row written after the run settled restarts it.
        XCTAssertEqual(
            poll(
                snap("completed", ("assistant_message", "completed", "A"), ("assistant_message", "completed", "B")),
                last: done, steady: t0, at: 1.2),
            MirrorPoll(view: done2, steadySince: t0 + 1.2, again: true))
        XCTAssertEqual(
            poll(snap("completed", ("assistant_message", "completed", "A")), last: done, steady: t0, at: 1.5),
            MirrorPoll(view: done, steadySince: t0, again: false), "settled and unchanged for 1.5 s")
        XCTAssertEqual(poll(snap("running"), last: done, steady: t0, at: 2).steadySince, nil)
        // A failed read after the reply showed keeps it on screen, reads
        // again, and does not count toward the 1.5 s.
        XCTAssertEqual(poll(nil, last: done, steady: t0, at: 1), MirrorPoll(view: done, steadySince: nil, again: true))
        XCTAssertEqual(
            poll(nil, last: working, steady: nil, at: 1), MirrorPoll(view: working, steadySince: nil, again: true))
        XCTAssertEqual(
            poll(snap("completed", ("assistant_message", "completed", "A")), last: done, steady: nil, at: 1.4),
            MirrorPoll(view: done, steadySince: t0 + 1.4, again: true))
        // Before anything showed, a missing message reads as before.
        let pending = view(nil, waited: 5)
        XCTAssertEqual(
            poll(nil, last: nil, steady: nil, at: 0), MirrorPoll(view: pending, steadySince: nil, again: true))
        XCTAssertEqual(poll(nil, last: pending, steady: nil, at: 0).view, pending)
        let queued = view(nil, toThread: true)
        XCTAssertEqual(
            mirrorPoll(nil, last: queued, steadySince: nil, waited: 20, toThread: true, now: t0).view.offersOpen, true)
    }
}
